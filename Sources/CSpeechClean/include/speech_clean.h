// The shared text cleanup, a Rust library: SichangHe/agent_manager zulip-voice/speech-clean (`src/ffi.rs`), built by scripts/speech-clean.
#include <stdint.h>
#include <stddef.h>

typedef struct Cleaner Cleaner;

Cleaner *sc_new(const uint8_t *user_toml, size_t len, char **problems);
void sc_free(Cleaner *c);
char *sc_clean(const Cleaner *c, const uint8_t *text, size_t len);
void sc_free_text(char *text);
uint32_t sc_question_ms(const Cleaner *c);
uint32_t sc_paragraph_ms(const Cleaner *c);
