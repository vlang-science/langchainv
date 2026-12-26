// Package retrievers provides fast, zero-dependency Locality-Sensitive Hashing
// (LSH) document deduplication, MinHash Jaccard similarity retrieval, SimHash
// cosine fingerprinting, and p-stable Euclidean LSH vector indexing backed by
// V's standard library `x.lsh`.
module retrievers

import context
import json2
import langchainv.schema
import x.lsh

// LSHConfig configures MinHash banding and shingling for LSHRetriever and deduplication.
@[params]
pub struct LSHConfig {
pub:
	num_perm     int             = 128
	bands        int             = 16
	seed         u64             = 42
	shingle_mode lsh.ShingleMode = .word
	shingle_k    int             = 5
	lowercase    bool            = true
	threshold    f64             = 0.3
	default_k    int             = 5
}

// NearDuplicatePair describes two indexed documents whose estimated Jaccard similarity
// meets or exceeds the configured threshold.
pub struct NearDuplicatePair {
pub:
	left_index  int
	right_index int
	score       f64
}

// LSHRetriever performs approximate near-duplicate retrieval over indexed documents
// using `x.lsh.DocumentIndex` and implements `schema.Retriever`.
pub struct LSHRetriever {
pub:
	config    LSHConfig
	documents []schema.Document
mut:
	index lsh.DocumentIndex
}

fn (c LSHConfig) to_document_config() !lsh.DocumentConfig {
	if c.num_perm <= 0 || c.bands <= 0 {
		return error('LSH num_perm and bands must be positive')
	}
	if c.num_perm % c.bands != 0 {
		return error('LSH num_perm (${c.num_perm}) must be divisible by bands (${c.bands})')
	}
	if c.threshold < 0.0 || c.threshold > 1.0 {
		return error('LSH threshold must be in [0.0, 1.0]')
	}
	if c.default_k <= 0 {
		return error('LSH default_k must be positive')
	}
	return lsh.DocumentConfig{
		num_perm: c.num_perm
		seed:     c.seed
		bands:    c.bands
		shingle:  lsh.ShingleConfig{
			mode:  c.shingle_mode
			k:     if c.shingle_k > 0 { c.shingle_k } else { 5 }
			lower: c.lowercase
		}
	}
}

// new_lsh_retriever builds a MinHash LSH document index over `documents`.
pub fn new_lsh_retriever(documents []schema.Document, config LSHConfig) !LSHRetriever {
	doc_cfg := config.to_document_config()!
	texts := documents.map(it.page_content)
	index := lsh.new_document_index(texts, doc_cfg)!
	return LSHRetriever{
		config:    config
		documents: documents.clone()
		index:     index
	}
}

// near_duplicates returns all document index pairs whose MinHash Jaccard estimate
// is at least `threshold`, sorted by descending similarity.
pub fn (r &LSHRetriever) near_duplicates(threshold f64) []NearDuplicatePair {
	matches := r.index.similar(threshold)
	mut out := []NearDuplicatePair{cap: matches.len}
	for m in matches {
		out << NearDuplicatePair{
			left_index:  m.i
			right_index: m.j
			score:       m.score
		}
	}
	return out
}

// exact_jaccard computes the exact shingle-set Jaccard similarity between two indexed documents.
pub fn (r &LSHRetriever) exact_jaccard(i int, j int) !f64 {
	return r.index.exact(i, j)
}

// deduplicate_documents removes near-duplicate documents whose MinHash Jaccard
// estimate meets or exceeds `config.threshold`, keeping the first occurrence.
pub fn deduplicate_documents(documents []schema.Document, config LSHConfig) ![]schema.Document {
	if documents.len <= 1 {
		return documents.clone()
	}
	retriever := new_lsh_retriever(documents, config)!
	pairs := retriever.near_duplicates(config.threshold)
	mut dropped := map[int]bool{}
	for p in pairs {
		if !dropped[p.left_index] {
			dropped[p.right_index] = true
		}
	}
	mut unique := []schema.Document{cap: documents.len}
	for idx, doc in documents {
		if !dropped[idx] {
			unique << doc
		}
	}
	return unique
}

// get_relevant_documents implements `schema.Retriever` by scoring indexed documents
// against `query` using MinHash signatures and optional metadata filters.
pub fn (r LSHRetriever) get_relevant_documents(mut ctx context.Context, query string, options schema.RetrievalOptions) ![]schema.Document {
	ctx_err := ctx.err()
	if ctx_err !is none {
		return ctx_err
	}
	k := if options.k > 0 { options.k } else { r.config.default_k }
	if k <= 0 || r.documents.len == 0 {
		return []schema.Document{}
	}
	doc_cfg := r.config.to_document_config()!
	mut corpus := []string{cap: r.documents.len + 1}
	for doc in r.documents {
		corpus << doc.page_content
	}
	corpus << query
	query_idx := r.documents.len
	tmp := lsh.new_document_index(corpus, doc_cfg)!

	mut scored := []RankedHit{}
	for i, doc in r.documents {
		if !matches_metadata_filter(doc.metadata, options.filter) {
			continue
		}
		score := tmp.estimate(i, query_idx)!
		if score >= r.config.threshold {
			scored << RankedHit{
				idx:   i
				score: score
			}
		}
	}
	scored.sort(a.score > b.score)
	limit := if k < scored.len { k } else { scored.len }
	mut out := []schema.Document{cap: limit}
	for i in 0 .. limit {
		hit := scored[i]
		doc := r.documents[hit.idx]
		mut meta := doc.metadata.clone()
		meta['lsh_jaccard_estimate'] = json2.Any(hit.score)
		out << schema.Document{
			page_content: doc.page_content
			metadata:     meta
			score:        f32(hit.score)
		}
	}
	return out
}

// simhash_fingerprint produces a 64-bit Rademacher hyperplane cosine fingerprint
// for a numeric embedding vector using `x.lsh.simhash`.
pub fn simhash_fingerprint(vec []f64, seed u64) u64 {
	return lsh.simhash(vec, seed)
}

// simhash_similarity estimates angular similarity in `[0, 1]` from two 64-bit SimHash fingerprints.
pub fn simhash_similarity(a u64, b u64) f64 {
	return lsh.simhash_similarity(a, b)
}

// EuclideanLSHIndex wraps `x.lsh.EuclideanIndex` for approximate L1/L2 vector candidate retrieval.
pub struct EuclideanLSHIndex {
mut:
	index lsh.EuclideanIndex
	docs  map[string]schema.Document
}

// new_euclidean_lsh_index constructs a multi-table p-stable LSH vector index.
pub fn new_euclidean_lsh_index(num_tables int, bucket_width f64, norm lsh.StableNorm, seed u64) !EuclideanLSHIndex {
	idx := lsh.new_euclidean_index(num_tables, bucket_width, norm, seed)!
	return EuclideanLSHIndex{
		index: idx
		docs:  map[string]schema.Document{}
	}
}

// insert adds a document and its embedding vector into the p-stable LSH tables.
pub fn (mut e EuclideanLSHIndex) insert(id string, vec []f64, doc schema.Document) ! {
	if id.trim_space() == '' {
		return error('EuclideanLSHIndex document id must not be empty')
	}
	e.index.insert(id, vec)
	e.docs[id] = doc
}

// query_candidates returns unique documents sharing at least one LSH bucket with `vec`.
pub fn (e &EuclideanLSHIndex) query_candidates(vec []f64) ![]schema.Document {
	ids := e.index.query(vec)!
	mut out := []schema.Document{cap: ids.len}
	for id in ids {
		if doc := e.docs[id] {
			out << doc
		}
	}
	return out
}
