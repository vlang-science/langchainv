module retrievers

import context
import json2
import langchainv.schema
import x.lsh

fn test_lsh_deduplicate_documents_and_near_duplicates() {
	docs := [
		schema.new_document('the quick brown fox jumps over the lazy dog in the forest'),
		schema.new_document('the quick brown fox jumped over the lazy dog in the forest'),
		schema.new_document('quantum error correction uses stabilizer codes and decoders'),
	]
	retriever := new_lsh_retriever(docs, LSHConfig{
		num_perm:  128
		bands:     16
		seed:      42
		threshold: 0.4
	}) or { panic(err) }

	pairs := retriever.near_duplicates(0.4)
	assert pairs.len == 1
	assert pairs[0].left_index == 0
	assert pairs[0].right_index == 1
	assert pairs[0].score >= 0.4

	exact := retriever.exact_jaccard(0, 1) or { panic(err) }
	assert exact > 0.6

	unique := deduplicate_documents(docs, LSHConfig{
		num_perm:  128
		bands:     16
		seed:      42
		threshold: 0.4
	}) or { panic(err) }
	assert unique.len == 2
	assert unique[0].page_content == docs[0].page_content
	assert unique[1].page_content == docs[2].page_content
}

fn test_lsh_retriever_schema_interface_and_metadata_filter() {
	docs := [
		schema.Document{
			page_content: 'post quantum cryptography uses lattice based key encapsulation'
			metadata:     {
				'topic': json2.Any('pqc')
			}
		},
		schema.Document{
			page_content: 'post quantum cryptography with hash based digital signatures'
			metadata:     {
				'topic': json2.Any('signatures')
			}
		},
		schema.Document{
			page_content: 'classical linear algebra solves dense symmetric matrices'
			metadata:     {
				'topic': json2.Any('linalg')
			}
		},
	]
	retriever := new_lsh_retriever(docs, LSHConfig{
		num_perm:  128
		bands:     16
		seed:      7
		threshold: 0.2
	}) or { panic(err) }

	mut ctx := context.background()
	hits := retriever.get_relevant_documents(mut ctx, 'post quantum cryptography lattice key encapsulation',
		schema.RetrievalOptions{
			k:      2
			filter: {
				'topic': json2.Any('pqc')
			}
		}) or { panic(err) }
	assert hits.len == 1
	assert (hits[0].metadata['topic'] or { json2.Any('') }).str() == 'pqc'
	assert hits[0].score >= 0.2
}

fn test_simhash_and_euclidean_lsh_index() {
	fp_a := simhash_fingerprint([1.0, 0.9, 0.1, 0.0], 42)
	fp_b := simhash_fingerprint([1.0, 0.85, 0.12, 0.01], 42)
	fp_opp := simhash_fingerprint([-1.0, -0.9, -0.1, 0.0], 42)
	sim_near := simhash_similarity(fp_a, fp_b)
	sim_opp := simhash_similarity(fp_a, fp_opp)
	assert sim_near >= 0.7
	assert sim_opp <= 0.3
	assert sim_near > sim_opp

	mut idx := new_euclidean_lsh_index(8, 2.0, lsh.StableNorm.l2, 99) or { panic(err) }
	idx.insert('near', [1.0, 2.0, 3.0], schema.new_document('near doc')) or { panic(err) }
	idx.insert('far', [100.0, -80.0, 50.0], schema.new_document('far doc')) or { panic(err) }
	candidates := idx.query_candidates([1.05, 1.98, 3.02]) or { panic(err) }
	assert candidates.len >= 1
	mut found_near := false
	for c in candidates {
		if c.page_content == 'near doc' {
			found_near = true
		}
	}
	assert found_near
}
