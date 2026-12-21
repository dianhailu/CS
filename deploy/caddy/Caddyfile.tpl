{
	# Certificates are issued per site block below.
	auto_https disable_redirects
}

# Admin UI, Open API, uploads, and the CS gateway.
{$CHATWIKI_HTTPS_ADMIN} {
	tls {$CHATWIKI_TLS_DIRECTIVE}
	encode gzip
	handle /cs* {
		reverse_proxy 127.0.0.1:{$CS_GATEWAY_PORT}
	}
	handle {
		reverse_proxy 127.0.0.1:{$CHAT_SERVICE_PORT}
	}
}

# Website LiveChat H5 / PC / WebSocket / channel webhooks.
{$CHATWIKI_HTTPS_H5} {
	tls {$CHATWIKI_TLS_DIRECTIVE}
	reverse_proxy 127.0.0.1:{$H5_SERVICE_PORT}
}

{$CHATWIKI_HTTPS_PC} {
	tls {$CHATWIKI_TLS_DIRECTIVE}
	reverse_proxy 127.0.0.1:{$PC_SERVICE_PORT}
}

{$CHATWIKI_HTTPS_WS} {
	tls {$CHATWIKI_TLS_DIRECTIVE}
	reverse_proxy 127.0.0.1:{$WS_SERVICE_PORT}
}

{$CHATWIKI_HTTPS_PUSH} {
	tls {$CHATWIKI_TLS_DIRECTIVE}
	reverse_proxy 127.0.0.1:{$PUSH_SERVICE_PORT}
}
