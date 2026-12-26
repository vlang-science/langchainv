module security

import json2
import x.secret

fn test_provider_credential_redacts_in_str_and_json() {
	raw_key := 'sk-live-super-secret-value-1234567890'
	cred := new_provider_credential('openai', raw_key) or { panic(err) }
	assert !cred.is_empty()
	assert cred.reveal() == raw_key

	rendered := '${cred}'
	assert !rendered.contains(raw_key)
	assert rendered.contains(secret.redacted_marker)

	encoded := json2.encode(cred)
	assert !encoded.contains(raw_key)
	assert encoded.contains(secret.redacted_marker)
}

fn test_provider_credential_rejects_empty_inputs() {
	new_provider_credential('', 'sk-test-123456') or {
		assert err.msg().contains('provider')
		return
	}
	assert false, 'expected empty provider to fail'
}

fn test_provider_credential_rejects_empty_api_key() {
	new_provider_credential('anthropic', '   ') or {
		assert err.msg().contains('API key')
		return
	}
	assert false, 'expected empty API key to fail'
}
