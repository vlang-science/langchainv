// Package security wraps provider credentials using V stdlib `x.secret`
// so API keys format and serialize as `[REDACTED]` in logs and traces.
module security

import x.secret

// ProviderCredential holds a provider identifier alongside a redacted API key.
pub struct ProviderCredential {
pub:
	provider string
	api_key  secret.Secret
}

// new_provider_credential constructs a redacted ProviderCredential for `provider`.
pub fn new_provider_credential(provider string, api_key string) !ProviderCredential {
	trimmed_provider := provider.trim_space()
	trimmed_key := api_key.trim_space()
	if trimmed_provider == '' {
		return error('provider name must not be empty')
	}
	if trimmed_key == '' {
		return error('${trimmed_provider} API key must not be empty')
	}
	return ProviderCredential{
		provider: trimmed_provider
		api_key:  secret.new(trimmed_key)
	}
}

// wrap_secret wraps a raw credential string in `x.secret.Secret`.
pub fn wrap_secret(value string) secret.Secret {
	return secret.new(value)
}

// reveal returns the wrapped plaintext API key for header injection only.
pub fn (c ProviderCredential) reveal() string {
	return secret.reveal(c.api_key)
}

// is_empty reports whether the wrapped API key is blank.
pub fn (c ProviderCredential) is_empty() bool {
	return secret.reveal(c.api_key).trim_space() == ''
}

// str formats the credential with the API key always redacted.
pub fn (c ProviderCredential) str() string {
	return 'ProviderCredential{provider: "${c.provider}", api_key: ${c.api_key}}'
}
