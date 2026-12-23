// The shared text cleanup, a Rust library: SichangHe/agent_manager zulip-voice/speech-clean (`src/ffi.rs`), built by scripts/speech-clean.
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
#include <sys/types.h>

typedef struct Cleaner Cleaner;
typedef struct Joiner Joiner;

Cleaner *sc_new(const uint8_t *user_toml, size_t len, char **problems);
void sc_free(Cleaner *c);
char *sc_clean(const Cleaner *c, const uint8_t *text, size_t len);
void sc_free_text(char *text);
ssize_t sc_before_paragraph_mark(const uint8_t *text, size_t len);

char *sc_steps(const Cleaner *c, const uint8_t *cleaned, size_t len);
Joiner *sc_join_new(const Cleaner *c, uint32_t rate);
void sc_join_sentence(Joiner *j, const float *audio, size_t n, const uint8_t *text, size_t len);
void sc_join_end_part(Joiner *j, uint32_t pause_ms);
float *sc_join_finish(Joiner *j, bool paragraph, size_t *n);
void sc_free_audio(float *audio, size_t n);
