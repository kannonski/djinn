/* BearSSL's TLS server engine behind a few plain functions, for zig/tls.zig. */

#include <stdlib.h>
#include <string.h>
#include "bearssl.h"

#define MAX_CHAIN 8

typedef struct {
	br_ssl_server_context sc;
	br_x509_certificate chain[MAX_CHAIN];
	br_ec_private_key sk;
	unsigned char key[32];
	unsigned char buf[BR_SSL_BUFSIZE_BIDI];
} seyir_tls;

/* A server connection for an ECDSA P-256 key and its chain (DER), seeded. */
seyir_tls *seyir_tls_new(const unsigned char *const *certs, const size_t *lens, size_t n,
	const unsigned char key[32], const unsigned char seed[32])
{
	seyir_tls *t;
	br_ssl_engine_context *e;
	size_t i;

	if (n == 0 || n > MAX_CHAIN) return NULL;
	t = calloc(1, sizeof *t);
	if (t == NULL) return NULL;
	for (i = 0; i < n; i++) {
		t->chain[i].data = (unsigned char *)certs[i];
		t->chain[i].data_len = lens[i];
	}
	memcpy(t->key, key, 32);
	t->sk.curve = BR_EC_secp256r1;
	t->sk.x = t->key;
	t->sk.xlen = 32;
	/* The issuer's key type only matters to static ECDH suites, which browsers don't offer. */
	br_ssl_server_init_full_ec(&t->sc, t->chain, n, BR_KEYTYPE_EC, &t->sk);
	e = &t->sc.eng;
	br_ssl_engine_set_versions(e, BR_TLS12, BR_TLS12);
	/* Writes never wait on a read: no renegotiation midway. */
	br_ssl_engine_add_flags(e, BR_OPT_NO_RENEGOTIATION);
	br_ssl_engine_set_buffer(e, t->buf, sizeof t->buf, 1);
	br_ssl_engine_inject_entropy(e, seed, 32);
	if (!br_ssl_server_reset(&t->sc)) {
		free(t);
		return NULL;
	}
	return t;
}

void seyir_tls_free(seyir_tls *t)
{
	volatile unsigned char *k = t->key;
	size_t i;
	for (i = 0; i < sizeof t->key; i++) k[i] = 0;
	free(t);
}

unsigned seyir_tls_state(seyir_tls *t) { return br_ssl_engine_current_state(&t->sc.eng); }

int seyir_tls_error(seyir_tls *t) { return br_ssl_engine_last_error(&t->sc.eng); }

/* 0: records to send, 1: room for records received, 2: room for data to send, 3: data received. */
unsigned char *seyir_tls_buf(seyir_tls *t, int which, size_t *len)
{
	br_ssl_engine_context *e = &t->sc.eng;
	switch (which) {
	case 0: return br_ssl_engine_sendrec_buf(e, len);
	case 1: return br_ssl_engine_recvrec_buf(e, len);
	case 2: return br_ssl_engine_sendapp_buf(e, len);
	default: return br_ssl_engine_recvapp_buf(e, len);
	}
}

void seyir_tls_ack(seyir_tls *t, int which, size_t n)
{
	br_ssl_engine_context *e = &t->sc.eng;
	switch (which) {
	case 0: br_ssl_engine_sendrec_ack(e, n); break;
	case 1: br_ssl_engine_recvrec_ack(e, n); break;
	case 2: br_ssl_engine_sendapp_ack(e, n); break;
	default: br_ssl_engine_recvapp_ack(e, n); break;
	}
}

void seyir_tls_flush(seyir_tls *t) { br_ssl_engine_flush(&t->sc.eng, 0); }

void seyir_tls_close(seyir_tls *t) { br_ssl_engine_close(&t->sc.eng); }
