''--replace-fail 'join(getAgentDir(), "auth.json")' 'process.env.PI_SANDBOX_AUTH_FILE ?? join(getAgentDir(), "auth.json")' ''
