// Package agents defines typed parser errors shared by agents and executors.
module agents

// ParseError marks model output that an agent parser could not understand.
// Executors can recover from it without hiding transport or tool failures.
pub struct ParseError {
pub:
	message string
}

// new_parse_error creates a typed parser error.
pub fn new_parse_error(message string) ParseError {
	return ParseError{
		message: message
	}
}

// msg returns the parser error message, implementing IError.
pub fn (err ParseError) msg() string {
	return err.message
}

// code returns a stable code for the malformed-output error category.
pub fn (err ParseError) code() int {
	return 422
}

// ParserErrorFormatter turns a parse failure into the observation shown to the
// agent on its next planning step.
pub type ParserErrorFormatter = fn (message string) string

// ParserErrorHandler enables recovery from typed ParseError failures. When the
// formatter is omitted, the parser error message is used as the observation.
pub struct ParserErrorHandler {
pub:
	formatter ?ParserErrorFormatter
}

// new_parser_error_handler creates a handler with a custom observation formatter.
pub fn new_parser_error_handler(formatter ParserErrorFormatter) ParserErrorHandler {
	return ParserErrorHandler{
		formatter: formatter
	}
}
