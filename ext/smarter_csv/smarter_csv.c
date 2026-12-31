#include "ruby.h"
#include "ruby/encoding.h"
#include "ruby/version.h"
#include <stdio.h>
#include <stdbool.h>
#include <string.h>
#include <stdlib.h>
#include <errno.h>

#ifdef __ARM_NEON
  #include <arm_neon.h>
#elif defined(__SSE2__)
  #include <immintrin.h>
#endif

#include "vendor/eisel_lemire.h" /* Eisel-Lemire decimal->double, correctly rounded (fast_float) */

/*
 * rb_hash_new_capa() was added in Ruby 3.2. For older Ruby versions,
 * we fall back to rb_hash_new() which doesn't pre-allocate capacity.
 */
#if defined(RUBY_API_VERSION_MAJOR) && (RUBY_API_VERSION_MAJOR > 3 || (RUBY_API_VERSION_MAJOR == 3 && RUBY_API_VERSION_MINOR >= 2))
  /* Ruby 3.2+ has rb_hash_new_capa */
#else
  #define rb_hash_new_capa(capa) rb_hash_new()
#endif

VALUE SmarterCSV = Qnil;
VALUE eMalformedCSVError = Qnil;
VALUE Parser = Qnil;

// Shared empty string to avoid allocating new empty strings for each empty CSV field.
// Empty fields are common in CSV files, and with strip_whitespace enabled (default),
// whitespace-only fields also become empty. Reusing a single frozen empty string
// significantly reduces object allocations and GC pressure.
VALUE Qempty_string = Qnil;

// Cached symbol IDs for fast options hash lookups (computed once at init)
static ID id_col_sep, id_quote_char, id_row_sep, id_missing_header_prefix;
static ID id_strip_whitespace, id_remove_empty_hashes, id_remove_empty_values;
static ID id_quote_escaping, id_convert_values_to_numeric, id_remove_zero_values;
static ID id_nil_values_matching, id_field_size_limit;
static VALUE eFieldSizeLimitExceeded = Qnil;
static ID id_only, id_except, id_quote_boundary;
static ID id_only_headers, id_except_headers, id_keep_cols, id_strict;
static ID id_keep_bitmap, id_keep_extra_cols, id_early_exit_after_sym;
static ID id_backslash, id_standard;
static ID id_decimal_precision, id_float, id_bigdecimal;
static ID id_BigDecimal; /* the Kernel#BigDecimal() method (require 'bigdecimal' done in Ruby) */

/* ================================================================================
 * ParseContext — wraps all per-file parse options as a GC-managed TypedData object.
 *
 * Building a context once after headers are loaded eliminates the ~10 rb_hash_aref
 * calls that rb_parse_line_to_hash performs on every row.  The hot path calls
 * parse_line_to_hash_ctx_c(line, ctx) instead of parse_line_to_hash_c(line, headers, opts).
 * ================================================================================ */
typedef struct {
  /* Separator and quoting config — copied into C buffers, no Ruby GC tracking needed */
  char  col_sep_buf[8];
  int   col_sep_len;
  char  quote_char_val;
  char  row_sep_buf[16];
  int   row_sep_len;
  char  prefix_buf[64];
  const char *prefix_str;      /* "column_" literal or points into prefix_buf */

  /* Boolean parse flags */
  bool strip_ws;
  bool remove_empty;
  bool remove_empty_values;
  bool remove_zero_values;
  bool allow_escaped_quotes;   /* quote_escaping == :backslash */
  bool quote_boundary_standard;
  long field_size_limit;       /* 0 = no limit (see field_transform_opts) */

  /* Numeric conversion: 0=off, 1=all, 2=only listed keys, 3=except listed keys */
  int  numeric_mode;

  /* Decimal handling: 0=float, 1=auto (BigDecimal above 16 sig digits), 2=bigdecimal */
  int  decimal_precision;

  /* Column filter bitmap (xmalloc'd; NULL when no filtering active) */
  bool *keep_bitmap;
  long  keep_bitmap_len;
  bool  keep_extra_columns;
  bool  has_only;
  long  early_exit_after;      /* column index after which we stop; -1 = no early exit */

  /* Hash allocation hint (set once at context creation) */
  long  hash_capa;

  /* GC-tracked Ruby values — must be marked in the mark callback */
  VALUE headers;
  VALUE numeric_keys;          /* Qnil when not used */
} parse_context_t;

__attribute__((cold)) static void parse_context_mark(void *ptr) {
  parse_context_t *ctx = (parse_context_t *)ptr;
#if defined(RUBY_API_VERSION_MAJOR) && (RUBY_API_VERSION_MAJOR > 2 || (RUBY_API_VERSION_MAJOR == 2 && RUBY_API_VERSION_MINOR >= 7))
  rb_gc_mark_movable(ctx->headers);
  rb_gc_mark_movable(ctx->numeric_keys);
#else
  rb_gc_mark(ctx->headers);
  if (!NIL_P(ctx->numeric_keys)) rb_gc_mark(ctx->numeric_keys);
#endif
}

#if defined(RUBY_API_VERSION_MAJOR) && (RUBY_API_VERSION_MAJOR > 2 || (RUBY_API_VERSION_MAJOR == 2 && RUBY_API_VERSION_MINOR >= 7))
__attribute__((cold)) static void parse_context_compact(void *ptr) {
  parse_context_t *ctx = (parse_context_t *)ptr;
  ctx->headers      = rb_gc_location(ctx->headers);
  ctx->numeric_keys = rb_gc_location(ctx->numeric_keys);
}
#endif

__attribute__((cold)) static void parse_context_free(void *ptr) {
  parse_context_t *ctx = (parse_context_t *)ptr;
  if (ctx->keep_bitmap) xfree(ctx->keep_bitmap);
  xfree(ctx);
}

__attribute__((cold)) static size_t parse_context_memsize(const void *ptr) {
  const parse_context_t *ctx = (const parse_context_t *)ptr;
  size_t sz = sizeof(parse_context_t);
  if (ctx->keep_bitmap) sz += (size_t)ctx->keep_bitmap_len * sizeof(bool);
  return sz;
}

static const rb_data_type_t parse_context_type = {
  "SmarterCSV::ParseContext",
  {
    parse_context_mark,
    parse_context_free,
    parse_context_memsize,
#if defined(RUBY_API_VERSION_MAJOR) && (RUBY_API_VERSION_MAJOR > 2 || (RUBY_API_VERSION_MAJOR == 2 && RUBY_API_VERSION_MINOR >= 7))
    parse_context_compact,
#else
    0,
#endif
  },
  0, 0,
  RUBY_TYPED_FREE_IMMEDIATELY | RUBY_TYPED_WB_PROTECTED
};

/* Scan [p, end) for the first `quote` char or backslash; returns a pointer to it,
 * or `end` if neither occurs. NEON (arm64) or SSE2 (x86-64) processes 16 bytes per
 * iteration; scalar fallback elsewhere. Ported from smarter_json's fj_scan_str.
 *
 * Used by the quoted-field slow path in :backslash escaping mode, where the only bytes
 * that can change parser state inside a quoted field are the quote char (closing /
 * doubled) and the backslash (escape). Bulk-skipping the plain content between them
 * keeps the byte-by-byte state machine's behavior but avoids stepping every byte.
 * In RFC mode the slow path uses a plain memchr-to-quote instead (only one byte class
 * matters there), so this two-class scan is reserved for backslash mode. */
static inline const char *scan_quote_or_backslash(const char *p, const char *end, char quote) {
#ifdef __ARM_NEON
  const uint8x16_t vq  = vdupq_n_u8((uint8_t)quote);
  const uint8x16_t vbs = vdupq_n_u8((uint8_t)'\\');
  while (p + 16 <= end) {
    uint8x16_t chunk = vld1q_u8((const uint8_t *)p);
    uint8x16_t m     = vorrq_u8(vceqq_u8(chunk, vq), vceqq_u8(chunk, vbs));
    /* movemask emulation (Oj's technique): pack to 4 bits/byte, then ctz/4. */
    uint8x8_t  res   = vshrn_n_u16(vreinterpretq_u16_u8(m), 4);
    uint64_t   mask  = vget_lane_u64(vreinterpret_u64_u8(res), 0);
    if (__builtin_expect(mask != 0, 0)) {  /* most 16-byte chunks contain neither */
      mask &= 0x8888888888888888ull;
      return p + (__builtin_ctzll(mask) >> 2);
    }
    p += 16;
  }
#elif defined(__SSE2__)
  const __m128i vq  = _mm_set1_epi8(quote);
  const __m128i vbs = _mm_set1_epi8('\\');
  while (p + 16 <= end) {
    __m128i chunk = _mm_loadu_si128((const __m128i *)p);
    __m128i m     = _mm_or_si128(_mm_cmpeq_epi8(chunk, vq), _mm_cmpeq_epi8(chunk, vbs));
    int     mask  = _mm_movemask_epi8(m);  /* one bit per byte that matched */
    if (__builtin_expect(mask != 0, 0)) {  /* most 16-byte chunks contain neither */
      return p + __builtin_ctz(mask);
    }
    p += 16;
  }
#endif
  for (; p < end; p++) {
    if (*p == quote || *p == '\\') return p;
  }
  return end;
}

static VALUE unescape_quotes(char *str, long len, char quote_char, rb_encoding *encoding) {
  // Fast path: scan for any doubled quote pair. If none present, the field has
  // nothing to unescape — emit it directly via rb_enc_str_new and skip the
  // temp buffer + byte-by-byte copy. memchr is SIMD-optimized; the scan cost
  // is far less than the malloc/free pair this avoids.
  char *p = str;
  char *end = str + len;
  while ((p = memchr(p, quote_char, end - p))) {
    if (p + 1 < end && *(p + 1) == quote_char) goto needs_unescape;
    p++;
  }
  return rb_enc_str_new(str, len, encoding);

needs_unescape:
  // Slow path: at least one doubled quote pair was found. Allocate a temp
  // buffer and walk byte-by-byte, collapsing "" → ".
  {
    char *buf = ALLOC_N(char, len);
    long j = 0;
    for (long i = 0; i < len; i++) {
      if (str[i] == quote_char && i + 1 < len && str[i + 1] == quote_char) {
        buf[j++] = quote_char;
        i++; // skip second quote
      } else {
        buf[j++] = str[i];
      }
    }
    VALUE out = rb_enc_str_new(buf, j, encoding);
    xfree(buf);
    return out;
  }
}

/* Helper: build the 2-element [elements, data_size] tuple returned by rb_parse_csv_line.
 * Aligns this function's return shape with parse_csv_line_ruby and rb_parse_line_to_hash_ctx:
 * data_size = -1 signals "unclosed quoted field — needs more data". */
static inline __attribute__((always_inline))
VALUE return_parser_result(VALUE elements, long data_size) {
  VALUE result = rb_ary_new_capa(2);
  rb_ary_push(result, elements);
  rb_ary_push(result, LONG2FIX(data_size));
  return result;
}

/* Same, but with a third element `true` when the row may continue on the next line:
 *   - the line ends with a doubled quote inside a quoted field, which was closed there, or
 *   - parsing stopped early (headers: { only: }), and a later quoted field is still open.
 * The reader checks the following lines to decide this, see line_lookahead.rb. */
static inline __attribute__((always_inline))
VALUE return_line_result(VALUE elements, long data_size, bool may_continue) {
  VALUE result = return_parser_result(elements, data_size);
  if (__builtin_expect(may_continue, 0)) rb_ary_push(result, Qtrue);
  return result;
}

/* Byte set stripped by Ruby's String#strip: space, \t, \n, \v, \f, \r, and \0.
 * trim_field must match it exactly so the C path strips the same characters as the
 * Ruby path's fields.each(&:strip!) — e.g. the stray trailing \r a mixed LF/CRLF
 * file leaves at the end of a field. */
static inline __attribute__((always_inline))
bool ruby_strip_byte(char c) {
  return c == ' ' || (c >= '\t' && c <= '\r') || c == '\0';
}

/* For a column that is not kept (headers: { only: } / { except: }): true when the field counts as blank
 * for the blank-row test. Same test as the Ruby path, which uses String#strip on every field of the row. */
static inline bool skipped_field_is_blank(const char *start, long len) {
  for (long j = 0; j < len; j++) {
    if (!ruby_strip_byte(start[j])) return false;
  }
  return true;
}

/* Helper: trim leading/trailing whitespace (Ruby String#strip semantics) from a field
 * when strip_ws is set. Sets *out_start to the first kept byte and returns the trimmed
 * length (0 when the field is empty or all whitespace). This is the trim performed at
 * every field boundary in all three parsers; kept always_inline so each call site
 * compiles to the same code as the hand-written loops it replaces (no performance cost). */
static inline __attribute__((always_inline))
long trim_field(char *field, long field_len, bool strip_ws, char **out_start) {
  char *trim_start = field;
  char *trim_end   = field + field_len - 1;
  if (strip_ws) {
    while (trim_start <= trim_end && ruby_strip_byte(*trim_start)) trim_start++;
    while (trim_end >= trim_start && ruby_strip_byte(*trim_end)) trim_end--;
  }
  *out_start = trim_start;
  return (trim_end >= trim_start) ? (trim_end - trim_start + 1) : 0;
}

/* A field after quote-stripping and trimming: where its content starts, how long it
 * is, and whether it still contains quote characters that need unescaping. */
typedef struct {
  char *start;
  long  len;
  bool  has_quotes;
} extracted_field;

/* Helper: turn a raw field slice into the values every extraction site needs.
 * Strips a surrounding pair of quote chars (if present), trims whitespace via
 * trim_field, and reports whether the result still has embedded quotes (true for a
 * quoted field, or any field containing the quote char). This is the common prefix
 * before each field is pushed/inserted, in all three parsers' slow paths.
 * always_inline + return-by-value so the struct is dissolved into registers and each
 * call site compiles to the same code as the old inline block (no performance cost). */
static inline __attribute__((always_inline))
extracted_field extract_field(char *raw_field, long field_len, bool strip_ws, char quote_char_val) {
  bool quoted = (field_len >= 2 && raw_field[0] == quote_char_val && raw_field[field_len - 1] == quote_char_val);
  if (quoted) {
    raw_field++;       // Skip opening quote
    field_len -= 2;    // Exclude both quotes from length
  }
  char *trim_start;
  long trimmed_len = trim_field(raw_field, field_len, strip_ws, &trim_start);
  extracted_field result = {
    trim_start,
    trimmed_len,
    quoted || (trimmed_len > 0 && memchr(trim_start, quote_char_val, trimmed_len))
  };
  return result;
}

/* Helper: is a closing quote at p actually a field close? Valid only when followed by
 * the column separator, the row separator, or end of line. Pure read — touches none of
 * the quote loop's state (in_quotes/field_started/etc). Mirrors the inline lookahead
 * copied into all three parsers' quote machines; always_inline so it compiles to the
 * same code as the hand-written block. */
static inline __attribute__((always_inline))
bool is_valid_close(const char *p, const char *endP,
                    const char *col_sepP, long col_sep_len,
                    const char *row_sepP, long row_sep_len) {
  /* Each separator comparison is bounded by endP: a separator truncated by
   * end-of-line is not a separator (and reading past endP would be out of bounds). */
  bool valid_close = (p + 1 >= endP);
  if (!valid_close && p + 1 + col_sep_len <= endP) {
    valid_close = true;
    for (long j = 0; j < col_sep_len; j++) {
      if (*(p + 1 + j) != *(col_sepP + j)) { valid_close = false; break; }
    }
  }
  if (!valid_close && row_sep_len > 0 && p + 1 + row_sep_len <= endP) {
    valid_close = true;
    for (long j = 0; j < row_sep_len; j++) {
      if (*(p + 1 + j) != *(row_sepP + j)) { valid_close = false; break; }
    }
  }
  return valid_close;
}

/* Helper: strip a trailing row separator from the line (pointer adjustment, no string
 * mutation). If the last row_sep_len bytes at endP match row_sepP, move endP back past
 * them; otherwise leave endP untouched. The row_sep_len > 0 guard means callers can
 * pass (NULL, 0) for "no separator known yet" without an outer if. Shared by
 * rb_parse_line_to_hash and rb_parse_line_to_hash_ctx; always_inline keeps the chomp
 * site as cheap as the hand-written check it replaces. */
static inline __attribute__((always_inline))
char *chomp_row_sep(char *endP, long line_len, const char *row_sepP, long row_sep_len) {
  /* When the row separator is a lone LF, mirror Ruby's String#chomp("\n") exactly:
   * remove a trailing "\r\n", "\n", or "\r" — the trailing \r is part of the LINE
   * TERMINATOR, not data (CRLF lines read with row_sep "\n"). The Ruby path chomps
   * with String#chomp (parser.rb), so the C path must match or the surviving \r
   * corrupts values (strip_whitespace: false) and invalidates a close-quote on the
   * last field of a CRLF line. */
  if (row_sep_len == 1 && row_sepP[0] == '\n') {
    char *startP = endP - line_len;
    if (endP > startP && endP[-1] == '\n') endP--;
    if (endP > startP && endP[-1] == '\r') endP--;
    return endP;
  }
  if (row_sep_len > 0
      && line_len >= row_sep_len
      && memcmp(endP - row_sep_len, row_sepP, (size_t)row_sep_len) == 0) {
    endP -= row_sep_len;
  }
  return endP;
}

/* Returns the last quote between p and endP, or NULL. (memrchr is not available on macOS) */
static inline const char *last_quote(const char *p, const char *endP, char quote) {
  while (endP - p >= 64) {
    const char *block = endP - 64;
    unsigned char found = 0;
    for (int i = 0; i < 64; i++) found |= (unsigned char)(block[i] == quote);
    if (found) break;
    endP = block;
  }
  while (endP > p) {
    if (*--endP == quote) return endP;
  }
  return NULL;
}

/* Returns 1 if there is a column separator directly before the position, otherwise 0.
 * Returns -1 if this separator overlaps with another one, e.g. ::: with col_sep '::' */
static inline int col_sep_before(const char *p, const char *position, const char *col_sepP, long col_sep_len) {
  const char *start = position - col_sep_len;
  if (position - p < col_sep_len || memcmp(start, col_sepP, (size_t)col_sep_len) != 0) return 0;
  for (long i = 1; i < col_sep_len && start - i >= p; i++) {
    if (memcmp(start - i, col_sepP, (size_t)col_sep_len) == 0) return -1;
  }
  return 1;
}

/* Returns 1 when the line ends inside a quoted field, or with a doubled quote in it, otherwise 0.
 * Returns -1 when this can't be decided because column separators overlap.
 * p is the start of a field. Only for quote_boundary: :standard, without backslash escaping.
 *
 * Looks at the quotes from the end of the line, because the last ones usually decide.
 * For a group of adjacent quotes:
 *   closing: the group is followed by a separator or by the end of the line
 *   opening: the group is at the start of a field
 *
 *   number  closing  opening   field is open after the group
 *   odd     yes      no        no
 *   any     no       yes       yes
 *   odd     yes      yes       the opposite of before the group
 *   all others                 same as before the group */
static int ends_in_quoted_field(const char *p, const char *endP, const char *col_sepP, long col_sep_len, const char *row_sepP, long row_sep_len, char quote, bool strip_ws) {
  bool opposite = false;
  const char *last = endP;

  while ((last = last_quote(p, last, quote)) != NULL) {
    const char *first = last;
    while (first > p && *(first - 1) == quote) first--;
    bool odd = ((last - first) & 1) == 0;
    bool closing = is_valid_close(last, endP, col_sepP, col_sep_len, row_sepP, row_sep_len);

    if (odd || !closing) {
      const char *before = first;
      int opening;
      for (;;) {
        opening = before == p ? 1 : col_sep_before(p, before, col_sepP, col_sep_len);
        if (opening != 0) break;
        if (!strip_ws || (*(before - 1) != ' ' && *(before - 1) != '\t') || *(before - 1) == *col_sepP) break;
        before--;
      }
      if (opening < 0) return -1;

      if (closing && !opening) return opposite;
      if (!closing && opening) return !opposite;
      if (closing) opposite = !opposite;
    }
    last = first;
  }
  return opposite; /* no field is open at p */
}

/* Used when parsing stops after the last wanted column (headers: { only: }).
 * p is the start of the next field. Returns true when the line ends inside a quoted field,
 * by the same quoting rules as the parse loops below, or with a doubled quote in it. */
static bool rest_may_continue(char *p, char *endP, char *col_sepP, long col_sep_len, char *row_sepP, long row_sep_len, char quote_char_val, bool allow_escaped_quotes, bool quote_boundary_standard, bool strip_ws) {
  if (p < endP && allow_escaped_quotes && !memchr(p, '\\', endP - p)) allow_escaped_quotes = false; /* no backslash in the rest of the line */

  if (!allow_escaped_quotes) {
    if (!quote_boundary_standard) {
      unsigned char quote_count = 0; /* may overflow: only odd or even matters */
      for (const char *c = p; c < endP; c++) quote_count += (unsigned char)(*c == quote_char_val);
      return quote_count % 2 != 0;
    }
    int open = ends_in_quoted_field(p, endP, col_sepP, col_sep_len, row_sepP, row_sep_len, quote_char_val, strip_ws);
    if (open >= 0) return open;
    /* not decided: look at each field */
  } else if (!quote_boundary_standard) {
    bool in_quotes = false;
    for (; p < endP; p++) {
      if (*p == '\\') p++; /* skip the escaped character */
      else if (*p == quote_char_val) in_quotes = !in_quotes;
    }
    return in_quotes;
  }

  while (p < endP) {
    if (strip_ws) {
      while (p < endP && (*p == ' ' || *p == '\t') && *p != *col_sepP) p++;
    }

    if (p < endP && *p == quote_char_val) {
      p++;
      for (;;) {
        if (p >= endP) return true;
        p = allow_escaped_quotes ? (char *)scan_quote_or_backslash(p, endP, quote_char_val) : (char *)memchr(p, quote_char_val, endP - p);
        if (p == NULL || p == endP) return true;
        if (allow_escaped_quotes && *p == '\\') {
          p += 2; /* skip the escaped character */
        } else if (p + 1 < endP && *(p + 1) == quote_char_val) {
          p += 2; /* doubled quote */
        } else if (is_valid_close(p, endP, col_sepP, col_sep_len, row_sepP, row_sep_len)) {
          p++;
          break;
        } else {
          p++; /* quote inside a quoted field: literal */
        }
      }
    }

    /* go to the start of the next field */
    for (;;) {
      p = (p < endP) ? (char *)memchr(p, *col_sepP, endP - p) : NULL;
      if (p == NULL || p + col_sep_len > endP) return false;
      if (memcmp(p, col_sepP, (size_t)col_sep_len) == 0) break;
      p++;
    }
    p += col_sep_len;
  }
  return false;
}

static VALUE rb_parse_csv_line(VALUE self, VALUE line, VALUE col_sep, VALUE quote_char, VALUE max_size, VALUE has_quotes_val, VALUE strip_ws_val, VALUE allow_escaped_quotes_val, VALUE quote_boundary_standard_val, VALUE row_sep_val) {
  if (RB_TYPE_P(line, T_NIL) == 1) {
    return return_parser_result(rb_ary_new(), 0);
  }

  if (RB_TYPE_P(line, T_STRING) != 1) {
    rb_raise(rb_eTypeError, "ERROR in SmarterCSV.parse_line: line has to be a string or nil");
  }

  rb_encoding *encoding = rb_enc_get(line);
  char *startP = RSTRING_PTR(line);
  long line_len = RSTRING_LEN(line);
  char *endP = startP + line_len;
  char *p = startP;

  char *col_sepP = RSTRING_PTR(col_sep);
  long col_sep_len = RSTRING_LEN(col_sep);

  char *quoteP = RSTRING_PTR(quote_char);
  char quote_char_val = quoteP[0];

  VALUE elements = rb_ary_new();
  VALUE field;

  long element_count = 0;
  int max_fields = -1;
  if (max_size != Qnil) {
    max_fields = NUM2INT(max_size);
    if (max_fields < 0) {
      return return_parser_result(rb_ary_new(), 0);
    }
  }

  bool has_quotes = RTEST(has_quotes_val);
  bool strip_ws = RTEST(strip_ws_val);
  bool allow_escaped_quotes = RTEST(allow_escaped_quotes_val);
  bool quote_boundary_standard = RTEST(quote_boundary_standard_val);

  char *row_sepP = (RB_TYPE_P(row_sep_val, T_STRING)) ? RSTRING_PTR(row_sep_val) : NULL;
  long row_sep_len = (row_sepP) ? RSTRING_LEN(row_sep_val) : 0;

  // === FAST PATH: No quotes and single-character separator ===
  if (__builtin_expect(!has_quotes && col_sep_len == 1, 1)) {
    char sep = *col_sepP;
    char *sep_pos = NULL;

    while ((sep_pos = memchr(p, sep, endP - p))) {
      if ((max_fields >= 0) && (element_count >= max_fields)) {
        break;
      }

      long field_len = sep_pos - startP;
      char *raw_field = startP;
      char *trim_start;
      long trimmed_len = trim_field(raw_field, field_len, strip_ws, &trim_start);

      field = (trimmed_len > 0) ? rb_enc_str_new(trim_start, trimmed_len, encoding) : Qempty_string;
      rb_ary_push(elements, field);
      element_count++;

      p = sep_pos + 1;
      startP = p;
    }

    if ((max_fields < 0) || (element_count < max_fields)) {
      long field_len = endP - startP;
      char *raw_field = startP;
      char *trim_start;
      long trimmed_len = trim_field(raw_field, field_len, strip_ws, &trim_start);

      field = (trimmed_len > 0) ? rb_enc_str_new(trim_start, trimmed_len, encoding) : Qempty_string;
      rb_ary_push(elements, field);
    }

    return return_parser_result(elements, RARRAY_LEN(elements));
  }

  // === SLOW PATH: Quoted fields or multi-char separator ===
  long i;
  long backslash_count = 0;
  bool in_quotes = false;
  bool may_continue = false;
  bool col_sep_found = true;
  bool field_started = false;  // for quote_boundary_standard: true once field has non-boundary content

  while (p < endP) {
    /* A separator only matches when it fits completely before endP — a partial
     * separator truncated by end-of-line is field content, not a separator. */
    col_sep_found = (p + col_sep_len <= endP);
    if (col_sep_found) {
      for (i = 0; i < col_sep_len; i++) {
        if (*(p + i) != *(col_sepP + i)) {
          col_sep_found = false;
          break;
        }
      }
    }

    if (col_sep_found && !in_quotes) {
      if ((max_fields >= 0) && (element_count >= max_fields)) {
        break;
      }

      long field_len = p - startP;
      char *raw_field = startP;

      extracted_field f = extract_field(raw_field, field_len, strip_ws, quote_char_val);

      if (f.len == 0) {
        field = Qempty_string;
      } else if (f.has_quotes) {
        field = unescape_quotes(f.start, f.len, quote_char_val, encoding);
      } else {
        field = rb_enc_str_new(f.start, f.len, encoding);
      }

      rb_ary_push(elements, field);
      element_count++;

      p += col_sep_len;
      startP = p;
      backslash_count = 0;
      field_started = false;  // reset for next field
    } else {
      /* Backslash mode: NEON scan-ahead to the next quote OR backslash (Opt #7).
       * Inside a quoted field the only state-changing bytes are the quote char and the
       * backslash; bulk-skip the plain content between them. Skipped bytes are plain
       * content, which the byte-by-byte loop resets backslash_count to 0 on, so reset
       * it here whenever we actually move p. */
      if (allow_escaped_quotes && in_quotes) {
        const char *hit = scan_quote_or_backslash(p, endP, quote_char_val);
        if (hit != p) {
          backslash_count = 0;
          p = (char *)hit;
          if (p == endP) continue;  /* no quote/backslash before end → unclosed */
        }
      }

      if (allow_escaped_quotes && *p == '\\') {
        backslash_count++;
        if (__builtin_expect(quote_boundary_standard, 1) && !in_quotes) field_started = true;
      } else {
        if (*p == quote_char_val) {
          if (!allow_escaped_quotes || backslash_count % 2 == 0) {
            if (__builtin_expect(quote_boundary_standard, 1)) {
              if (in_quotes) {
                if (p + 2 < endP && *(p + 1) == quote_char_val) {
                  /* RFC doubled quote inside a quoted field ("" → ").
                   * Give this precedence over the closing-quote check, but only
                   * when another byte follows the doubled pair.
                   *
                   * Compatibility note: we intentionally do NOT force terminal
                   * "" to be consumed here. SmarterCSV has a long-standing lenient
                   * behavior for malformed tails like ...\"" in :double_quotes mode:
                   * the final quote may still close the field instead of turning the
                   * row into an unclosed-quote error. Issue #334 needs doubled-quote
                   * precedence for ..."",... (more content follows), but we keep the
                   * historical leniency for terminal ..."". */
                  p++;
                } else {
                  // closing quote: only valid if followed by col_sep, row_sep, or end of line
                  if (is_valid_close(p, endP, col_sepP, col_sep_len, row_sepP, row_sep_len)) {
                    in_quotes = false;
                    field_started = true;
                  } else if (p + 2 == endP && *(p + 1) == quote_char_val) {
                    may_continue = true; /* the next quote closes the field */
                  }
                  // else: quote inside quoted field → literal
                }
              } else if (!field_started) {
                in_quotes = true;     // opening quote at field boundary
                field_started = true;
              }
              // else: mid-field quote → treat as literal
            } else {
              in_quotes = !in_quotes;
            }
          }
        } else if (__builtin_expect(quote_boundary_standard, 1) && !in_quotes) {
          if (strip_ws) {
            if (*p != ' ' && *p != '\t') {
              field_started = true;
            } else if (!field_started) {
              startP = p + 1; /* advance past leading whitespace so quote-detection at extraction sees the quote */
            }
          } else {
            field_started = true;
          }
        }
        backslash_count = 0;
      }
      p++;
    }
  }

  if (in_quotes) {
    /* Unclosed quoted field at EOL: signal "needs more data" rather than raising.
     * Aligns with parse_csv_line_ruby and rb_parse_line_to_hash_ctx, which both
     * return data_size = -1 on this condition. The Reader's stitch loop consumes
     * the signal: append the next physical line and re-parse, or raise MalformedCSV
     * at EOF if the field never closes. The parser does not decide "ultimately
     * malformed"; the caller does. */
    return return_parser_result(rb_ary_new(), -1);
  }

  if ((max_fields < 0) || (element_count < max_fields)) {
    long field_len = endP - startP;
    char *raw_field = startP;

    extracted_field f = extract_field(raw_field, field_len, strip_ws, quote_char_val);

    if (f.len == 0) {
      field = Qempty_string;
    } else if (f.has_quotes) {
      field = unescape_quotes(f.start, f.len, quote_char_val, encoding);
    } else {
      field = rb_enc_str_new(f.start, f.len, encoding);
    }

    rb_ary_push(elements, field);
  }

  return return_line_result(elements, RARRAY_LEN(elements), may_continue);
}

// Efficiently combine two arrays into a hash (replaces headers.zip(values).to_h)
// This eliminates the intermediate array allocation from zip and the to_h conversion.
// For CSV files with many columns, this significantly reduces object allocations.
// Matches Ruby's zip behavior: pads with nil when values array is shorter than keys.
static VALUE rb_zip_to_hash(VALUE self, VALUE keys, VALUE values) {
  if (NIL_P(keys) || NIL_P(values)) return rb_hash_new();

  long keys_len = RARRAY_LEN(keys);
  long vals_len = RARRAY_LEN(values);

  VALUE hash = rb_hash_new_capa(keys_len);
  for (long i = 0; i < keys_len; i++) {
    VALUE val = (i < vals_len) ? rb_ary_entry(values, i) : Qnil;
    rb_hash_aset(hash, rb_ary_entry(keys, i), val);
  }
  return hash;
}

/*
 * ================================================================================
 * get_key_for_index - Helper to get the hash key for a given column index
 * ================================================================================
 *
 * For columns within the headers array, returns the corresponding header symbol.
 * For extra columns (beyond headers), generates a symbol like :column_7, :column_8, etc.
 *
 * This supports CSV files where some rows have more columns than the header row.
 */
static inline VALUE get_key_for_index(long index, VALUE headers, long headers_len, const char *prefix_str) {
  if (index < headers_len) {
    // Use existing header from the headers array
    return rb_ary_entry(headers, index);
  } else {
    // Generate a new key for extra columns: "column_7" -> :column_7.
    // Built as a UTF-8 Ruby string and interned via rb_str_intern: rb_intern on a
    // char* interns US-ASCII only and raises EncodingError for non-ASCII prefixes
    // (e.g. missing_header_prefix: "spalte_ä_"). Extra columns are rare, so the
    // extra allocation is not on the hot path.
    VALUE key_str = rb_enc_sprintf(rb_utf8_encoding(), "%s%ld", prefix_str, index + 1);
    return rb_str_intern(key_str);
  }
}

/*
 * ================================================================================
 * try_numeric_conversion - Attempt to convert a raw C string to integer or float
 * ================================================================================
 *
 * Tries to parse the trimmed field as an integer (strtol) or float (strtod).
 * Returns the converted Ruby numeric value, or Qundef if the field is not numeric.
 *
 * This avoids creating a Ruby String object for fields that will become numbers,
 * eliminating both the string allocation and the later regex + to_i/to_f in Ruby.
 *
 * Handles overflow: if strtol overflows (ERANGE), falls back to rb_cstr_to_inum
 * which produces a Ruby Bignum.
 */
static inline VALUE try_numeric_conversion(char *s, long n, int decimal_precision) {
  // Quick pre-check: first char must be a digit or a sign.
  char first = s[0];
  if (!((first >= '0' && first <= '9') || first == '+' || first == '-')) {
    return Qundef;
  }

  /* Single pass: validate the token against the same grammar as the Ruby path's
   * NUMERIC_REGEX = /\A[+-]?\d+(?:\.\d+)?\z/ and, in the same pass, extract everything
   * the fast paths need:
   *   - mantissa value m10 (exact for <= 18 digits; `overflow` flags beyond)
   *   - significant-digit count `sig` (leading zeros excluded; matches the Ruby
   *     significant_digits helper) — drives the :auto Float/BigDecimal split
   *   - base-10 exponent e10 (from the fraction length)
   * Exponent forms ("1e3", "12E5") are deliberately NOT numbers: in real-world CSV data
   * they are far more often identifiers than scientific notation (issue #345).
   * Anything the grammar rejects returns Qundef (stays a String), keeping the C and
   * Ruby paths byte-identical on what does and does not convert. */
  long i = 0;
  int neg = 0;
  if (s[i] == '+' || s[i] == '-') { neg = (s[i] == '-'); i++; }

  uint64_t m10 = 0;
  int  m10digits = 0;       /* mantissa digits accumulated into m10 (capped at 19) */
  long sig = 0;             /* significant digits (leading zeros excluded) */
  int  sig_started = 0;
  bool overflow = false;
  long int_digits = 0, frac_digits = 0;
  bool seen_dot = false;

  for (; i < n; i++) {
    char c = s[i];
    if (c >= '0' && c <= '9') {
      if (seen_dot) frac_digits++; else int_digits++;
      if (sig_started) sig++;
      else if (c != '0') { sig_started = 1; sig = 1; }
      if (m10digits < 19) { m10 = m10 * 10 + (uint64_t)(c - '0'); m10digits++; }
      else overflow = true;
    } else if (c == '.' && !seen_dot) {
      seen_dot = true;
    } else {
      return Qundef; /* invalid char for a number → not numeric */
    }
  }

  /* Enforce NUMERIC_REGEX exactly: an integer part is required; a dot requires a
   * fraction digit. */
  if (int_digits == 0) return Qundef;
  if (seen_dot && frac_digits == 0) return Qundef;

  bool is_decimal = seen_dot;

  if (!is_decimal) {
    /* Integer. Fast path when it fits in a long; otherwise a Ruby Integer/Bignum. */
    if (!overflow && m10digits <= 18) {
      long v = (long)m10;
      return LONG2NUM(neg ? -v : v);
    }
    VALUE str = rb_str_new(s, n);
    return rb_cstr_to_inum(RSTRING_PTR(str), 10, false);
  }

  /* Decimal (has a '.') — honor decimal_precision. 0=float, 1=auto, 2=bigdecimal */
  if (decimal_precision == 2 || (decimal_precision == 1 && sig > 16)) {
    VALUE str = rb_str_new(s, n);
    return rb_funcall(rb_cObject, id_BigDecimal, 1, str);
  }

  /* Float. base-10 exponent = minus the fraction length. */
  int64_t e10 = -(int64_t)frac_digits;
  double d;
  if (!overflow && m10digits >= 1 && m10digits <= 19 && ((long)m10digits + e10) >= -307) {
    /* Eisel-Lemire is correctly-rounded for any nonzero mantissa that fits exactly in a
     * uint64 — i.e. up to 19 significant digits (the max 19-digit value ~1.0e19 is below
     * UINT64_MAX ~1.8e19). Verified bit-for-bit vs the stdlib over 1..19-digit ties. */
    d = (m10 == 0) ? (neg ? -0.0 : 0.0) : fj_eisel_lemire_s2d(e10, m10, neg);
  } else {
    /* >19 digits / subnormal magnitude (very long fraction): fall back to Ruby's own correctly-rounded
     * strtod (rb_cstr_to_dbl) — the exact conversion String#to_f uses — so the C path and the
     * Ruby path produce the identical double on every platform, not just where the system
     * strtod happens to be correctly rounded. The token is pre-validated, so badcheck=0. */
    VALUE str = rb_str_new(s, n);
    d = rb_cstr_to_dbl(RSTRING_PTR(str), 0);
  }
  return DBL2NUM(d);
}

/*
 * leading_whitespace_len - byte length (1, 2, or 3) of the whitespace character at the start of
 * `s` (with `len` bytes available), or 0 if `s` does not start with whitespace.
 *
 * "Whitespace" here matches Ruby's [[:space:]] / Rails' String#blank? — the Unicode White_Space
 * set — so the C blank check stays consistent with the Ruby fallback path (hash_transformations).
 * ASCII bytes are handled with a single comparison; the multibyte arms are only reached when a
 * byte >= 0x80 appears, so all-ASCII fields pay nothing extra.
 */
static inline int leading_whitespace_len(const char *s, long len) {
  if (len < 1) return 0;
  unsigned char b0 = (unsigned char)s[0];
  if (b0 == 0x20 || (b0 >= 0x09 && b0 <= 0x0D)) return 1;  // space (most common) then \t \n \v \f \r
  if (b0 < 0x80) return 0;                                 // any other ASCII byte: not whitespace
  if (len < 2) return 0;
  unsigned char b1 = (unsigned char)s[1];
  if (b0 == 0xC2 && (b1 == 0x85 || b1 == 0xA0)) return 2;  // U+0085 NEL, U+00A0 NBSP
  if (len < 3) return 0;
  unsigned char b2 = (unsigned char)s[2];
  if (b0 == 0xE1 && b1 == 0x9A && b2 == 0x80) return 3;    // U+1680 OGHAM SPACE MARK
  if (b0 == 0xE2) {
    // U+2000..U+200A (E2 80 80..8A) — note: 0x8B is U+200B ZERO WIDTH SPACE, NOT whitespace.
    // U+2028 LINE SEP (A8), U+2029 PARA SEP (A9), U+202F NARROW NBSP (AF), U+205F MMSP (E2 81 9F).
    if (b1 == 0x80 && ((b2 >= 0x80 && b2 <= 0x8A) || b2 == 0xA8 || b2 == 0xA9 || b2 == 0xAF)) return 3;
    if (b1 == 0x81 && b2 == 0x9F) return 3;
    return 0;
  }
  if (b0 == 0xE3 && b1 == 0x80 && b2 == 0x80) return 3;    // U+3000 IDEOGRAPHIC SPACE
  return 0;
}

/*
 * ================================================================================
 * Transformation options struct - passed to insert_field_into_hash to avoid
 * repeating 10+ parameters at each of the 4 field-insertion call sites.
 * ================================================================================
 */
typedef struct {
  VALUE hash;               // Lazily allocated: starts as Qnil, allocated on first insert
  VALUE headers;
  VALUE numeric_keys;
  rb_encoding *encoding;
  const char *prefix_str;
  long headers_len;
  long hash_capa;           // Pre-computed capacity for lazy hash allocation
  long field_size_limit;    // 0 = no limit; raw field bytes above this raise FieldSizeLimitExceeded
  int numeric_mode;         // 0=off, 1=all, 2=only, 3=except
  int decimal_precision;    // 0=float, 1=auto (BigDecimal above 16 sig digits), 2=bigdecimal
  bool remove_empty_values;
  bool remove_zero_values;
} field_transform_opts;

/*
 * ensure_hash_allocated - Lazily allocate the hash on first field insertion.
 * Avoids rb_hash_new_capa + GC registration for rows that are entirely blank
 * or filtered out (all values removed by transforms).
 */
static inline void ensure_hash_allocated(field_transform_opts *opts) {
  if (__builtin_expect(NIL_P(opts->hash), 0)) {
    opts->hash = rb_hash_new_capa(opts->hash_capa);
  }
}

/*
 * ================================================================================
 * insert_field_into_hash - Process a single parsed field and insert into hash
 * ================================================================================
 *
 * Applies the full transformation pipeline to a single field:
 *   1. Skip empty/blank fields (when remove_empty_values is true)
 *   2. Skip zero values via string scan (when remove_zero_values is true)
 *      Works independently of numeric conversion — matches /\A0+(?:\.0+)?\z/
 *   3. Try numeric conversion (strtol/strtod) — avoids Ruby String allocation
 *   4. Insert the final value into the hash as String
 *
 * For quoted fields, pass is_quoted=true — it routes the value through quote
 * unescaping. Numeric conversion runs the same as for unquoted fields: quoting
 * does NOT suppress conversion ("42" in quotes becomes 42), matching the Ruby
 * path, where hash_transformations sees the already-unquoted value.
 *
 * Returns: true if the field had a non-blank value, false otherwise. A removed zero counts as a non-blank value.
 *          (Used to track all_blank for remove_empty_hashes.)
 */
static inline __attribute__((always_inline)) bool insert_field_into_hash(
    field_transform_opts *opts,
    char *trim_start, long trimmed_len,
    long element_count, bool is_quoted,
    char quote_char_val, rb_encoding *encoding
) {
  // 0. Overrun protection: check the RAW field size BEFORE any conversion, so an
  // oversized digit-only field raises here instead of being converted to a huge
  // Integer (Bignum conversion cost grows with the square of the digit count —
  // the exact overrun field_size_limit exists to prevent). Same error and message
  // as the Ruby path's post-parse check; on_bad_row can quarantine it as usual.
  if (opts->field_size_limit > 0 && trimmed_len > opts->field_size_limit) {
    rb_raise(eFieldSizeLimitExceeded,
             "Field exceeds field_size_limit of %ld bytes (got %ld bytes)",
             opts->field_size_limit, trimmed_len);
  }

  VALUE key = get_key_for_index(element_count, opts->headers, opts->headers_len, opts->prefix_str);

  // 1. Empty/blank field handling
  // A field is blank if it is zero-length or consists entirely of whitespace characters.
  // "Whitespace" matches Ruby's BLANK_RE = /\A[[:space:]]*\z/ (and Rails' String#blank?) — the
  // Unicode White_Space set — so this stays consistent with the Ruby fallback path.
  if (opts->remove_empty_values) {
    bool is_blank = true;
    long i = 0;
    while (i < trimmed_len) {
      int w = leading_whitespace_len(trim_start + i, trimmed_len - i);
      if (w == 0) { is_blank = false; break; }
      i += w;
    }
    if (is_blank) return false;  // skip blank value
  }

  if (trimmed_len == 0) {
    ensure_hash_allocated(opts);
    rb_hash_aset(opts->hash, key, Qempty_string);
    return false;  // not a non-blank value
  }

  // 2. String-based zero check — matches /\A[+-]?0+(?:\.0+)?\z/
  // Works independently of numeric conversion: "0", "00", "0.0", "00.00", "+0", "-0.00" etc.
  // Outer quotes are stripped before this call, so the check applies equally
  // to quoted ("0") and unquoted (0) fields.
  if (opts->remove_zero_values) {
    char c0 = trim_start[0];  // trimmed_len > 0 guaranteed (zero-length handled above)
    // Index i skips an optional leading sign; bail right away if the first byte can't begin a zero.
    long i = (c0 == '0') ? 0
           : (c0 == '+' || c0 == '-') ? 1
           : trimmed_len;
    if (i < trimmed_len && trim_start[i] == '0') {
      while (i < trimmed_len && trim_start[i] == '0') i++;
      if (i == trimmed_len) return true;  // all zeros, e.g. "0", "00", "+0", "-00": removed, but the row is not blank
      if (trim_start[i] == '.') {
        i++;
        long dot_pos = i;
        while (i < trimmed_len && trim_start[i] == '0') i++;
        // Valid if we consumed everything AND had at least one zero after dot
        if (i == trimmed_len && i > dot_pos) return true;  // e.g. "0.0", "00.00", "+0.0", "-0.00"
      }
    }
  }

  // 4. Try numeric conversion before creating a Ruby string
  if (opts->numeric_mode > 0) {
    bool do_convert = (opts->numeric_mode == 1) ||
                      (opts->numeric_mode == 2 && rb_hash_lookup2(opts->numeric_keys, key, Qfalse) == Qtrue) ||
                      (opts->numeric_mode == 3 && rb_hash_lookup2(opts->numeric_keys, key, Qfalse) != Qtrue);
    if (do_convert) {
      VALUE numeric = try_numeric_conversion(trim_start, trimmed_len, opts->decimal_precision);
      if (numeric != Qundef) {
        ensure_hash_allocated(opts);
        rb_hash_aset(opts->hash, key, numeric);
        return true;
      }
    }
  }

  // 5. Not numeric: insert as string.
  // Use unescape_quotes for quoted fields to handle embedded doubled quotes ("" → ").
  // For simple quoted fields like "hello" with no embedded quotes, unescape_quotes
  // returns the content unchanged (just like rb_enc_str_new would).
  VALUE field = is_quoted
    ? unescape_quotes(trim_start, trimmed_len, quote_char_val, encoding)
    : rb_enc_str_new(trim_start, trimmed_len, encoding);
  ensure_hash_allocated(opts);
  rb_hash_aset(opts->hash, key, field);

  /* Blank-ROW semantics: the Ruby path's row test is `value.strip.empty?`, and
   * String#strip also removes NUL bytes — so a field of only strip-set bytes
   * (space, \t, \n, \v, \f, \r, \0) is inserted as data but must NOT mark the
   * row non-blank. The first-byte check keeps this off the hot path: real
   * values almost never start with a strip-set byte here (strip_whitespace
   * already trimmed them when it is on). */
  if (ruby_strip_byte(trim_start[0])) {
    for (long j = 1; j < trimmed_len; j++) {
      if (!ruby_strip_byte(trim_start[j])) return true;
    }
    return false; /* only strip-set bytes → row-blank */
  }
  return true;
}

/* nil_values_matching must be matched against the RAW string value of a field, before
 * numeric conversion or zero-removal (the Ruby hash-transformation order). When the option
 * is set, the C parser therefore defers those two value transformations to the Ruby side:
 * numeric_mode stays 0 and remove_zero_values is forced off, so fields reach
 * hash_transformations as raw Strings. */
static inline bool defer_value_transforms_to_ruby(VALUE options_hash) {
  return RTEST(rb_hash_aref(options_hash, ID2SYM(id_nil_values_matching)));
}

/* Converts a name or an Array of names to a Hash { name => true }.
 * A Hash lookup takes the same time for any number of names. */
static VALUE names_to_hash(VALUE names) {
  VALUE ary = rb_Array(names); // wrap single value in array if needed
  VALUE hash = rb_hash_new();
  for (long i = 0; i < RARRAY_LEN(ary); i++) rb_hash_aset(hash, rb_ary_entry(ary, i), Qtrue);
  RB_GC_GUARD(ary);
  return hash;
}

/* Helper: parse the convert_values_to_numeric option into a mode + Hash of keys.
 * mode: 0=off, 1=all, 2=only listed keys, 3=except listed keys.
 * Writes through the out-params only when the option is set, so callers must
 * pre-initialize *out_mode = 0 and *out_keys = Qnil. Shared by rb_parse_line_to_hash
 * and rb_new_parse_context — identical logic, different storage (locals vs ctx fields).
 * always_inline so each call site compiles to the same code as the old inline block. */
static inline __attribute__((always_inline))
void parse_numeric_option(VALUE options_hash, int *out_mode, VALUE *out_keys) {
  VALUE convert_opt = rb_hash_aref(options_hash, ID2SYM(id_convert_values_to_numeric));
  if (RTEST(convert_opt)) {
    if (RB_TYPE_P(convert_opt, T_HASH)) {
      VALUE only_keys = rb_hash_aref(convert_opt, ID2SYM(id_only));
      VALUE except_keys = rb_hash_aref(convert_opt, ID2SYM(id_except));
      if (RTEST(only_keys)) {
        *out_mode = 2;
        *out_keys = names_to_hash(only_keys);
      } else if (RTEST(except_keys)) {
        *out_mode = 3;
        *out_keys = names_to_hash(except_keys);
      }
    } else {
      *out_mode = 1;  // convert all
    }
  }
}

/* Read decimal_precision into 0=float, 1=auto, 2=bigdecimal. Default :auto (1).
 * The option is validated and coerced to a symbol on the Ruby side before we get here. */
static inline int parse_decimal_precision(VALUE options_hash) {
  VALUE v = rb_hash_aref(options_hash, ID2SYM(id_decimal_precision));
  if (RB_TYPE_P(v, T_SYMBOL)) {
    ID s = SYM2ID(v);
    if (s == id_float) return 0;
    if (s == id_bigdecimal) return 2;
  }
  return 1; // :auto (also the default when unset)
}

/*
 * ================================================================================
 * rb_parse_line_to_hash - Parse CSV line directly into a Ruby Hash
 * ================================================================================
 *
 * This is the main parsing function that converts a CSV line directly into a hash.
 * It builds the hash during parsing to avoid intermediate array allocations.
 *
 * PERFORMANCE NOTES:
 * -----------------
 * - Builds hash directly during parsing (no intermediate values array)
 * - Uses a fast path for the common case (no quotes, single-char separator)
 * - Reuses a shared empty string (Qempty_string) to reduce allocations
 * - Tracks blank fields to support remove_empty_hashes option
 *
 * PARAMETERS:
 * -----------
 * @param line           - The CSV line to parse (Ruby String)
 * @param headers        - Array of header symbols for hash keys
 * @param col_sep        - Column separator string (e.g., ",")
 * @param quote_char     - Quote character string (e.g., "\"")
 * @param header_prefix  - Prefix for auto-generated column names (e.g., "column_")
 * @param has_quotes_val - Boolean: whether line contains quote characters (optimization hint)
 * @param strip_ws_val   - Boolean: whether to strip whitespace from field values
 * @param remove_empty_val - Boolean: if true, return nil for rows where all values are blank
 * @param remove_empty_values_val - Boolean: if true, don't add nil for missing columns
 *                                  (they'd be removed anyway by hash_transformations)
 *
 * RETURNS:
 * --------
 * A Ruby Array [hash, data_size] where:
 *   - hash is the parsed row as a Hash, or nil if all values were blank (and remove_empty_val is true)
 *   - data_size is the number of fields parsed (used to detect extra columns)
 *
 * EXAMPLE:
 * --------
 * Input:  line = "john,25,boston", headers = [:name, :age, :city]
 * Output: [{name: "john", age: "25", city: "boston"}, 3]
 *
 * Input:  line = "john,25,boston,extra" (more fields than headers)
 * Output: [{name: "john", age: "25", city: "boston", column_4: "extra"}, 4]
 */
__attribute__((hot)) static VALUE rb_parse_line_to_hash(VALUE self, VALUE line, VALUE headers, VALUE options_hash) {

  /* ----------------------------------------
   * SECTION 1: Handle nil/invalid input
   * ---------------------------------------- */
  if (NIL_P(line)) {
    return return_parser_result(Qnil, 0);
  }

  if (RB_TYPE_P(line, T_STRING) != 1) {
    rb_raise(rb_eTypeError, "ERROR in SmarterCSV.parse_line_to_hash: line has to be a string or nil");
  }

  /* ----------------------------------------
   * SECTION 2: Extract options from hash and convert to C types
   * ----------------------------------------
   * Options are extracted once per line using cached symbol IDs
   * for fast hash lookups (symbol comparison is pointer equality).
   */
  VALUE col_sep = rb_hash_aref(options_hash, ID2SYM(id_col_sep));
  VALUE quote_char = rb_hash_aref(options_hash, ID2SYM(id_quote_char));
  VALUE header_prefix = rb_hash_aref(options_hash, ID2SYM(id_missing_header_prefix));
  bool strip_ws = RTEST(rb_hash_aref(options_hash, ID2SYM(id_strip_whitespace)));
  bool remove_empty = RTEST(rb_hash_aref(options_hash, ID2SYM(id_remove_empty_hashes)));
  bool remove_empty_values = RTEST(rb_hash_aref(options_hash, ID2SYM(id_remove_empty_values)));
  bool remove_zero_values = RTEST(rb_hash_aref(options_hash, ID2SYM(id_remove_zero_values)));
  VALUE fsl_val = rb_hash_aref(options_hash, ID2SYM(id_field_size_limit));
  long field_size_limit = NIL_P(fsl_val) ? 0 : NUM2LONG(fsl_val);

  // Numeric conversion: supports true (all), {only: [...]}, {except: [...]}
  // numeric_mode: 0=off, 1=all, 2=only listed keys, 3=except listed keys
  int numeric_mode = 0;
  VALUE numeric_keys = Qnil;
  if (defer_value_transforms_to_ruby(options_hash)) {
    remove_zero_values = false; /* Ruby applies nil_values_matching first, then these */
  } else {
    parse_numeric_option(options_hash, &numeric_mode, &numeric_keys);
  }
  int decimal_precision = parse_decimal_precision(options_hash);

  // quote_escaping and quote_boundary are only needed in Section 5 (quoted/slow path).
  // They are declared here as forward declarations so Section 5 can set them lazily.
  bool allow_escaped_quotes = false;   // set in Section 5 on first entry
  bool quote_boundary_standard = false; // set in Section 5 on first entry

  rb_encoding *encoding = rb_enc_get(line);      // Preserve string encoding
  char *startP = RSTRING_PTR(line);              // Pointer to start of current field
  long line_len = RSTRING_LEN(line);
  char *endP = startP + line_len;                // End of line marker
  char *p = startP;                              // Current parsing position

  // Chomp: strip trailing row separator (pointer adjustment, no string mutation).
  // row_sep is also reused in Section 5 for the closing-quote boundary check.
  VALUE row_sep = rb_hash_aref(options_hash, ID2SYM(id_row_sep));
  if (!NIL_P(row_sep) && RB_TYPE_P(row_sep, T_STRING)) {
    endP = chomp_row_sep(endP, line_len, RSTRING_PTR(row_sep), RSTRING_LEN(row_sep));
  }

  char *col_sepP = RSTRING_PTR(col_sep);
  long col_sep_len = RSTRING_LEN(col_sep);

  char *quoteP = RSTRING_PTR(quote_char);
  char quote_char_val = quoteP[0];               // First char of quote string

  // Default prefix for extra columns is "column_" (e.g., :column_7)
  if (!NIL_P(header_prefix)) Check_Type(header_prefix, T_STRING);
  const char *prefix_str = NIL_P(header_prefix) ? "column_" : RSTRING_PTR(header_prefix);

  long headers_len = NIL_P(headers) ? 0 : RARRAY_LEN(headers);
  // Optimization hint: check if line contains quote characters
  bool has_quotes = (memchr(startP, quote_char_val, line_len) != NULL);

  /* ----------------------------------------
   * Column-filter bitmap for only_headers: / except_headers:
   * ----------------------------------------
   * keep_bitmap[i] = true  → include column i in the output hash
   * keep_bitmap[i] = false → skip column i (no Ruby allocation at all)
   * NULL when no filter is active — zero overhead on common path.
   *
   * Preferred source: options[:_keep_cols] — a Ruby Array of true/false values
   * precomputed once in reader.rb after headers are loaded (O(1) Set lookups).
   * Copying it here is O(headers_len) with O(1) per element — no rb_ary_includes.
   *
   * Fallback: build from only_headers/except_headers via rb_ary_includes (O(k)
   * per column, k = filter list length). Used only when _keep_cols is absent.
   *
   * Capped at 4096 columns; wider CSVs fall back to the Ruby-side
   * hash.select!/hash.reject! filter applied after return.
   *
   * The bitmap is a loop invariant: headers and filter settings never change between rows.
   * reader.rb precomputes it once as a packed binary String (_keep_bitmap) and also
   * pre-stores keep_extra_cols and early_exit_after, so C just does 3 hash lookups +
   * one memcpy instead of N rb_ary_entry calls on every row.
   *
   * alloca() keeps the allocation conditional: no-filter path never calls alloca(), so
   * the frame stays well below 4 KB and ___chkstk_darwin never fires on ARM64 macOS.
   */
  bool *keep_bitmap = NULL;
  /* In THIS (non-ctx) function the bitmap is alloca'd to headers_len on every call (see the alloca
   * sites below), so keep_bitmap[] is exactly headers_len long and headers_len is the correct bound
   * at all access sites. Do NOT mirror rb_parse_line_to_hash_ctx's keep_bitmap_len here: that variant
   * caches its bitmap across rows (where @headers can grow), so it must use the captured length; this
   * one rebuilds per call and does not. */
  bool keep_extra_columns = true; /* extra cols (> headers_len): keep by default */
  bool has_only = false;          /* true when only_headers: filtering is active */
  long early_exit_after = -1;     /* column index after which we stop; -1 = no early exit */

  /* Column-filter bitmap setup.
   *
   * _keep_cols is the gate key — checked with a single rb_hash_aref on every row:
   *   false (default) → no filtering; skip everything instantly.  ← COMMON CASE, zero overhead
   *   nil             → filter active (reader.rb path): check _keep_bitmap for the fast bitmap.
   *   Array           → backward-compat: direct C API callers passing _keep_cols as an Array.
   *
   * When _keep_cols is absent from the hash (nil from rb_hash_aref), it falls through to
   * deriving the bitmap from only_headers/except_headers directly (manual options hashes).
   *
   * only_headers: / except_headers: are RARELY used options.  The common path (no filtering)
   * pays exactly one rb_hash_aref and nothing else.
   */
  VALUE keep_cols_val = rb_hash_aref(options_hash, ID2SYM(id_keep_cols));
  if (keep_cols_val != Qfalse) {
    /* Not false: either nil (filter active / absent) or Array (backward-compat). */
    if (NIL_P(keep_cols_val)) {
      /* nil: reader.rb filter path — check _keep_bitmap, or fall back to deriving it. */
      VALUE prebuilt_bitmap = rb_hash_aref(options_hash, ID2SYM(id_keep_bitmap));
      if (RB_TYPE_P(prebuilt_bitmap, T_STRING)
          && headers_len > 0 && RSTRING_LEN(prebuilt_bitmap) >= headers_len) {
        /* Precomputed binary bitmap from reader.rb — one memcpy replaces N rb_ary_entry calls.
         * Copy before any Ruby API calls that could trigger GC compaction. */
        keep_bitmap = (bool *)alloca((size_t)headers_len * sizeof(bool));
        /* One byte per column in the String. Copied one by one, so the size of bool does not matter. */
        const char *bitmap_bytes = RSTRING_PTR(prebuilt_bitmap);
        for (long bi = 0; bi < headers_len; bi++) keep_bitmap[bi] = bitmap_bytes[bi] != 0;
        VALUE kec = rb_hash_aref(options_hash, ID2SYM(id_keep_extra_cols));
        keep_extra_columns = NIL_P(kec) ? true : RTEST(kec);
        VALUE exa = rb_hash_aref(options_hash, ID2SYM(id_early_exit_after_sym));
        early_exit_after = RB_INTEGER_TYPE_P(exa) ? NUM2LONG(exa) : -1;
        has_only = !keep_extra_columns;
      } else if (headers_len > 0 && headers_len <= 4096) {
        /* Last resort: derive from only_headers/except_headers directly.
         * Only reached when options hash is built manually without any _keep_* keys. */
        VALUE only_hdrs  = rb_hash_aref(options_hash, ID2SYM(id_only_headers));
        VALUE except_hdrs = rb_hash_aref(options_hash, ID2SYM(id_except_headers));
        bool has_except  = RB_TYPE_P(except_hdrs, T_ARRAY) && RARRAY_LEN(except_hdrs) > 0;
        has_only         = RB_TYPE_P(only_hdrs,  T_ARRAY) && RARRAY_LEN(only_hdrs)  > 0;
        if (has_only || has_except) {
          keep_bitmap = (bool *)alloca((size_t)headers_len * sizeof(bool));
          for (long bi = 0; bi < headers_len; bi++) {
            VALUE hdr = rb_ary_entry(headers, bi);
            keep_bitmap[bi] = has_only
              ? (rb_ary_includes(only_hdrs,   hdr) == Qtrue)
              : (rb_ary_includes(except_hdrs, hdr) != Qtrue);
          }
          keep_extra_columns = !has_only;
          bool strict = RTEST(rb_hash_aref(options_hash, ID2SYM(id_strict)));
          if (has_only && !strict) {
            for (long bi = headers_len - 1; bi >= 0; bi--) {
              if (keep_bitmap[bi]) { early_exit_after = bi; break; }
            }
          }
        }
      }
    } else if (RB_TYPE_P(keep_cols_val, T_ARRAY) && headers_len > 0 && headers_len <= 4096) {
      /* Backward-compat: _keep_cols Array from direct C API callers — O(headers_len) Ruby calls */
      keep_bitmap = (bool *)alloca((size_t)headers_len * sizeof(bool));
      long prebuilt_len = RARRAY_LEN(keep_cols_val);
      for (long bi = 0; bi < headers_len; bi++) {
        keep_bitmap[bi] = bi < prebuilt_len ? RTEST(rb_ary_entry(keep_cols_val, bi)) : false;
      }
      VALUE only_hdrs = rb_hash_aref(options_hash, ID2SYM(id_only_headers));
      has_only = RB_TYPE_P(only_hdrs, T_ARRAY) && RARRAY_LEN(only_hdrs) > 0;
      keep_extra_columns = !has_only;
      bool strict = RTEST(rb_hash_aref(options_hash, ID2SYM(id_strict)));
      if (has_only && !strict) {
        for (long bi = headers_len - 1; bi >= 0; bi--) {
          if (keep_bitmap[bi]) { early_exit_after = bi; break; }
        }
      }
    }
  }
  /* else: _keep_cols is false — no filtering, keep_bitmap stays NULL. COMMON CASE. */

  bool did_early_exit = false; /* set to true when early exit fires */
  bool may_continue = false;

  /* ----------------------------------------
   * SECTION 3: Initialize hash and tracking variables
   * ----------------------------------------
   * Hash is lazily allocated on first field insertion to avoid
   * rb_hash_new_capa + GC registration for rows that are entirely blank
   * or filtered out (all values removed by transforms).
   */
  long hash_size = headers_len > 0 ? headers_len : 16;
  long max_fields = line_len / (col_sep_len > 0 ? col_sep_len : 1) + 1; /* upper bound for the fields in this line */
  if (hash_size > max_fields) hash_size = max_fields;
  long element_count = 0;                        // Number of fields parsed
  bool all_blank = true;                         // Track if all fields are blank

  // Transformation options struct — shared across all field-insertion call sites
  field_transform_opts xform = {
    .hash = Qnil,                                // Lazily allocated on first insert
    .headers = headers,
    .numeric_keys = numeric_keys,
    .encoding = encoding,
    .prefix_str = prefix_str,
    .headers_len = headers_len,
    .hash_capa = hash_size,
    .numeric_mode = numeric_mode,
    .decimal_precision = decimal_precision,
    .remove_empty_values = remove_empty_values,
    .field_size_limit = field_size_limit,
    .remove_zero_values = remove_zero_values,
  };

  /* ========================================
   * SECTION 4: FAST PATH - No quotes, single-char separator
   * ========================================
   * This is the common case for most CSV files. We use memchr() for fast
   * separator scanning, avoiding character-by-character iteration.
   *
   * __builtin_expect hints to the compiler that this branch is likely taken.
   */
  if (endP == startP) {
    /* Empty line (after chomp) → zero fields, matching Ruby's "".split(col_sep, -1) == [].
     * Sections 6/7 then handle blank-row removal / nil-padding for ALL headers —
     * no column gets an empty string. */
  } else if (__builtin_expect(!has_quotes && col_sep_len == 1, 1)) {
    char sep = *col_sepP;
    char *sep_pos = NULL;

    /* Loop through each field by finding separator positions.
     * Two sub-paths to avoid per-field overhead in the common case:
     *   (a) no filter + no early exit → pure memchr loop, zero extra branches
     *   (b) filter active             → bitmap/early-exit checks per field
     */
    if (__builtin_expect(keep_bitmap == NULL && early_exit_after < 0, 1)) {
      /* --- (a) Common path: no column filter, no early exit --- */
      while ((sep_pos = memchr(p, sep, endP - p))) {
        long field_len   = sep_pos - startP;
        char *trim_start;
        long trimmed_len = trim_field(startP, field_len, strip_ws, &trim_start);
        if (insert_field_into_hash(&xform, trim_start, trimmed_len, element_count, false, quote_char_val, encoding))
          all_blank = false;
        element_count++;
        p = sep_pos + 1; startP = p;
      }
      /* Process last field */
      {
        long field_len   = endP - startP;
        char *trim_start;
        long trimmed_len = trim_field(startP, field_len, strip_ws, &trim_start);
        if (insert_field_into_hash(&xform, trim_start, trimmed_len, element_count, false, quote_char_val, encoding))
          all_blank = false;
        element_count++;
      }
    } else {
      /* --- (b) Filter path: column bitmap and/or early exit active --- */
      while ((sep_pos = memchr(p, sep, endP - p))) {
        long field_len   = sep_pos - startP;
        char *trim_start;
        long trimmed_len = trim_field(startP, field_len, strip_ws, &trim_start);
        if (!keep_bitmap || (element_count < headers_len ? keep_bitmap[element_count] : keep_extra_columns)) {
          if (insert_field_into_hash(&xform, trim_start, trimmed_len, element_count, false, quote_char_val, encoding))
            all_blank = false;
        } else if (all_blank && !skipped_field_is_blank(trim_start, trimmed_len)) {
          all_blank = false; /* a value in a column that is not kept: the row is not blank */
        }
        element_count++;
        if (early_exit_after >= 0 && element_count > early_exit_after) {
          did_early_exit = true;
          break;
        }
        p = sep_pos + 1; startP = p;
      }
      /* Process last field — skip on early exit */
      if (!did_early_exit) {
        long field_len   = endP - startP;
        char *trim_start;
        long trimmed_len = trim_field(startP, field_len, strip_ws, &trim_start);
        if (!keep_bitmap || (element_count < headers_len ? keep_bitmap[element_count] : keep_extra_columns)) {
          if (insert_field_into_hash(&xform, trim_start, trimmed_len, element_count, false, quote_char_val, encoding))
            all_blank = false;
        } else if (all_blank && !skipped_field_is_blank(trim_start, trimmed_len)) {
          all_blank = false; /* a value in a column that is not kept: the row is not blank */
        }
        element_count++;
      }
    }

  } else {
    /* ========================================
     * SECTION 5: SLOW PATH - Quoted fields or multi-char separator
     * ========================================
     * This handles complex cases:
     * - Fields containing the separator inside quotes: "hello,world"
     * - Multi-character separators like "::" or "\t\t"
     * - Escaped quotes using backslash: \"
     *
     * We must scan character-by-character to track quote state.
     *
     * quote_escaping and quote_boundary options are only needed here (Section 4
     * fast path never touches them), so we extract them lazily on first Section 5 entry.
     */
    VALUE quote_escaping_val = rb_hash_aref(options_hash, ID2SYM(id_quote_escaping));
    if (RB_TYPE_P(quote_escaping_val, T_SYMBOL)) {
      allow_escaped_quotes = (SYM2ID(quote_escaping_val) == id_backslash);
    }
    VALUE quote_boundary_val = rb_hash_aref(options_hash, ID2SYM(id_quote_boundary));
    quote_boundary_standard = (RB_TYPE_P(quote_boundary_val, T_SYMBOL) &&
                               SYM2ID(quote_boundary_val) == id_standard);
    /* row_sep reused from chomp above for the closing-quote boundary check */
    char *row_sepP2 = (RB_TYPE_P(row_sep, T_STRING)) ? RSTRING_PTR(row_sep) : NULL;
    long row_sep_len2 = (row_sepP2) ? RSTRING_LEN(row_sep) : 0;

    /* Opt #5 (C-side): if backslash mode is requested but the (chomped) line contains
     * no backslash character, backslash escaping cannot possibly affect parsing — a
     * backslash only matters immediately before a quote char. Downgrade to RFC mode
     * so the memchr-inside-quotes optimisation fires unconditionally for such lines.
     * This replaces the Ruby-side line.include?('\\') pre-scan that was on the hot
     * path: now the check happens here in C (one fast memchr), and only for lines
     * that actually reach Section 5 (i.e. lines that contain quote characters).
     * Unquoted lines never enter Section 5, so they pay zero cost for this check. */
    if (allow_escaped_quotes && !memchr(startP, '\\', endP - startP)) {
      allow_escaped_quotes = false;
    }

    long i;
    long backslash_count = 0;    // Track consecutive backslashes for escape detection
    bool in_quotes = false;      // Are we inside a quoted field?
    bool col_sep_found = true;
    bool field_started = false;  // for quote_boundary_standard: true once field has non-boundary content

    /* Cache first separator byte for fast pre-filtering */
    char sep_char_slow = *col_sepP;

    /* Scan through the line character by character */
    while (p < endP) {
      // Separator check: when in_quotes we can never be at a field boundary,
      // so skip the comparison entirely.
      // For single-char separator: direct byte compare.
      // For multi-char separator: pre-filter on first byte, then check the rest.
      if (!in_quotes && *p == sep_char_slow && p + col_sep_len <= endP) {
        /* The full separator must fit before endP — a partial separator truncated
         * by end-of-line is field content, not a separator. */
        col_sep_found = true;
        for (i = 1; i < col_sep_len; i++) {
          if (*(p + i) != *(col_sepP + i)) { col_sep_found = false; break; }
        }
      } else {
        col_sep_found = false;
      }

      // Found separator — !in_quotes is guaranteed by the block above
      if (col_sep_found) {
        long field_len = p - startP;
        char *raw_field = startP;

        extracted_field f = extract_field(raw_field, field_len, strip_ws, quote_char_val);

        if (!keep_bitmap || (element_count < headers_len ? keep_bitmap[element_count] : keep_extra_columns)) {
          if (insert_field_into_hash(&xform, f.start, f.len, element_count, f.has_quotes, quote_char_val, encoding))
            all_blank = false;
        } else if (all_blank && !skipped_field_is_blank(f.start, f.len)) {
          all_blank = false; /* a value in a column that is not kept: the row is not blank */
        }
        element_count++;

        /* Early exit: all required columns already collected — stop scanning */
        if (early_exit_after >= 0 && element_count > early_exit_after) {
          did_early_exit = true;
          may_continue = rest_may_continue(p + col_sep_len, endP, col_sepP, col_sep_len, row_sepP2, row_sep_len2, quote_char_val, allow_escaped_quotes, quote_boundary_standard, strip_ws);
          goto section5_done;
        }

        // Move past the separator to start of next field
        p += col_sep_len;
        startP = p;
        backslash_count = 0;
        field_started = false;   // reset for next field

      } else {
        /* Not at a separator (or inside quotes) - track quote state */

        /* RFC mode: inside quoted field, skip ahead to the next quote char.
         * Everything between here and the next quote is plain field content — no
         * separators or backslashes can appear (allow_escaped_quotes is false).
         * memchr() is SIMD-accelerated and handles typical field lengths in 1 call. */
        if (!allow_escaped_quotes && in_quotes) {
          char *next_quote = (char *)memchr(p, quote_char_val, endP - p);
          if (!next_quote) { p = endP; continue; }  /* no closing quote → unclosed */
          p = next_quote;  /* jump to quote char; fall through to quote-handling code */
        }

        /* Backslash mode: NEON scan-ahead to the next quote OR backslash (Opt #7).
         * The RFC memchr skip above only matters for one byte class; with escaping on
         * a backslash also changes state, so scan for both. Skipped bytes are plain
         * content (the byte-by-byte loop resets backslash_count to 0 on them), so reset
         * it here whenever we actually move p. */
        if (allow_escaped_quotes && in_quotes) {
          const char *hit = scan_quote_or_backslash(p, endP, quote_char_val);
          if (hit != p) {
            backslash_count = 0;
            p = (char *)hit;
            if (p == endP) continue;  /* no quote/backslash before end → unclosed */
          }
        }

        if (allow_escaped_quotes && *p == '\\') {
          // Count consecutive backslashes for escape sequence detection
          backslash_count++;
          if (__builtin_expect(quote_boundary_standard, 1) && !in_quotes) field_started = true;
        } else {
          if (*p == quote_char_val) {
            if (!allow_escaped_quotes || backslash_count % 2 == 0) {
              if (__builtin_expect(quote_boundary_standard, 1)) {
                if (in_quotes) {
                  if (p + 2 < endP && *(p + 1) == quote_char_val) {
                    /* RFC doubled quote inside a quoted field ("" → ").
                     * Give this precedence over the closing-quote check, but only
                     * when another byte follows the doubled pair.
                     *
                     * Compatibility note: we intentionally do NOT force terminal
                     * "" to be consumed here. SmarterCSV has a long-standing lenient
                     * behavior for malformed tails like ...\"" in :double_quotes mode:
                     * the final quote may still close the field instead of turning the
                     * row into an unclosed-quote error. Issue #334 needs doubled-quote
                     * precedence for ..."",... (more content follows), but we keep the
                     * historical leniency for terminal ..."". */
                    p++;
                  } else {
                    // closing quote: only valid if followed by col_sep, row_sep, or end of line
                    if (is_valid_close(p, endP, col_sepP, col_sep_len, row_sepP2, row_sep_len2)) {
                      in_quotes = false;
                      field_started = true;
                    } else if (p + 2 == endP && *(p + 1) == quote_char_val) {
                      may_continue = true; /* the next quote closes the field */
                    }
                    // else: quote inside quoted field → literal
                  }
                } else if (!field_started) {
                  in_quotes = true;     // opening quote at field boundary
                  field_started = true;
                }
                // else: mid-field quote → treat as literal
              } else {
                in_quotes = !in_quotes;
              }
            }
          } else if (__builtin_expect(quote_boundary_standard, 1) && !in_quotes) {
            if (strip_ws) {
              if (*p != ' ' && *p != '\t') {
                field_started = true;
              } else if (!field_started) {
                startP = p + 1; /* advance past leading whitespace so quote-detection at extraction sees the quote */
              }
            } else {
              field_started = true;
            }
          }
          backslash_count = 0;
        }
        p++;
      }
    }

    section5_done:;
    /* Unclosed quote at end of line (skip check on early exit):
     * Signal "needs more data" — the caller stitches the next physical line and re-parses.
     * We return [nil, -1] rather than raising so the read loop can handle multiline fields
     * without a separate pre-scan pass (detect_multiline). */
    if (!did_early_exit && in_quotes) {
      return return_parser_result(Qnil, -1);
    }

    /* Process the last field (same logic as above) — skip on early exit */
    if (!did_early_exit) {
      long field_len = endP - startP;
      char *raw_field = startP;

      extracted_field f = extract_field(raw_field, field_len, strip_ws, quote_char_val);

      if (!keep_bitmap || (element_count < headers_len ? keep_bitmap[element_count] : keep_extra_columns)) {
        if (insert_field_into_hash(&xform, f.start, f.len, element_count, f.has_quotes, quote_char_val, encoding))
          all_blank = false;
      } else if (all_blank && !skipped_field_is_blank(f.start, f.len)) {
        all_blank = false; /* a value in a column that is not kept: the row is not blank */
      }
      element_count++;
    }
  }

  /* ----------------------------------------
   * SECTION 6: Handle blank rows
   * ----------------------------------------
   * If remove_empty_hashes is enabled and all fields were blank,
   * return nil instead of the hash so the row can be skipped.
   * With lazy allocation, if all_blank is true, xform.hash is still Qnil —
   * no hash was ever allocated.
   *
   * If remove_empty_hashes is disabled, preserve the row as an empty hash.
   * This keeps parity with the Ruby path without impacting the normal
   * non-blank hot path.
   */
  if (all_blank) {
    if (remove_empty) {
      return return_line_result(Qnil, element_count, may_continue);
    }

    ensure_hash_allocated(&xform);
  } else if (!remove_empty) {
    ensure_hash_allocated(&xform); /* no hash yet when all values were removed as zeros */
  }

  /* ----------------------------------------
   * SECTION 7: Pad hash with nil for missing columns (conditional)
   * ----------------------------------------
   * Only add nil for missing columns when remove_empty_values is false.
   * When remove_empty_values is true, nils would be removed anyway by
   * hash_transformations, so we skip this for efficiency.
   */
  if (!remove_empty_values) {
    ensure_hash_allocated(&xform);
    for (long i = element_count; i < headers_len; i++) {
      if (!keep_bitmap || keep_bitmap[i]) {
        rb_hash_aset(xform.hash, rb_ary_entry(headers, i), Qnil);
      }
    }
  }

  /* ----------------------------------------
   * SECTION 8: Return result
   * ----------------------------------------
   * Return [hash, element_count] so caller can detect extra columns
   * (when element_count > headers_len) and extend headers if needed.
   */
  return return_line_result(xform.hash, element_count, may_continue);
}

/* ================================================================================
 * new_parse_context_c(headers, options_hash) → ParseContext
 *
 * Extracts all loop-invariant options from the options_hash once and stores them
 * in a C struct wrapped as a TypedData Ruby object.  Called once per file after
 * headers are known.  The returned context is passed to parse_line_to_hash_ctx_c
 * on every row, eliminating ~10 rb_hash_aref calls per row.
 * ================================================================================ */
__attribute__((cold)) static VALUE rb_new_parse_context(VALUE self, VALUE headers, VALUE options_hash) {
  parse_context_t *ctx;
  VALUE ctx_obj = TypedData_Make_Struct(rb_cObject, parse_context_t, &parse_context_type, ctx);

  /* Initialize all fields to safe defaults */
  memset(ctx, 0, sizeof(parse_context_t));
  ctx->headers          = headers;
  ctx->numeric_keys     = Qnil;
  ctx->keep_bitmap      = NULL;
  ctx->early_exit_after = -1;
  ctx->keep_extra_columns = true;

  /* col_sep */
  VALUE col_sep_val = rb_hash_aref(options_hash, ID2SYM(id_col_sep));
  if (RB_TYPE_P(col_sep_val, T_STRING)) {
    long len = RSTRING_LEN(col_sep_val);
    if (len > (long)(sizeof(ctx->col_sep_buf) - 1)) len = (long)(sizeof(ctx->col_sep_buf) - 1);
    memcpy(ctx->col_sep_buf, RSTRING_PTR(col_sep_val), (size_t)len);
    ctx->col_sep_buf[len] = '\0';
    ctx->col_sep_len = (int)len;
  } else {
    ctx->col_sep_buf[0] = ',';
    ctx->col_sep_buf[1] = '\0';
    ctx->col_sep_len    = 1;
  }

  /* quote_char */
  VALUE quote_char_v = rb_hash_aref(options_hash, ID2SYM(id_quote_char));
  ctx->quote_char_val = (RB_TYPE_P(quote_char_v, T_STRING) && RSTRING_LEN(quote_char_v) > 0)
                         ? RSTRING_PTR(quote_char_v)[0] : '"';

  /* row_sep */
  VALUE row_sep_v = rb_hash_aref(options_hash, ID2SYM(id_row_sep));
  if (RB_TYPE_P(row_sep_v, T_STRING)) {
    long len = RSTRING_LEN(row_sep_v);
    if (len > (long)(sizeof(ctx->row_sep_buf) - 1)) len = (long)(sizeof(ctx->row_sep_buf) - 1);
    memcpy(ctx->row_sep_buf, RSTRING_PTR(row_sep_v), (size_t)len);
    ctx->row_sep_buf[len] = '\0';
    ctx->row_sep_len = (int)len;
  }

  /* missing_header_prefix */
  VALUE header_prefix = rb_hash_aref(options_hash, ID2SYM(id_missing_header_prefix));
  if (NIL_P(header_prefix)) {
    ctx->prefix_str = "column_";
  } else {
    Check_Type(header_prefix, T_STRING);
    long len = RSTRING_LEN(header_prefix);
    if (len > (long)(sizeof(ctx->prefix_buf) - 1)) len = (long)(sizeof(ctx->prefix_buf) - 1);
    memcpy(ctx->prefix_buf, RSTRING_PTR(header_prefix), (size_t)len);
    ctx->prefix_buf[len] = '\0';
    ctx->prefix_str = ctx->prefix_buf;
  }

  /* Boolean flags */
  ctx->strip_ws            = RTEST(rb_hash_aref(options_hash, ID2SYM(id_strip_whitespace)));
  ctx->remove_empty        = RTEST(rb_hash_aref(options_hash, ID2SYM(id_remove_empty_hashes)));
  ctx->remove_empty_values = RTEST(rb_hash_aref(options_hash, ID2SYM(id_remove_empty_values)));
  ctx->remove_zero_values  = RTEST(rb_hash_aref(options_hash, ID2SYM(id_remove_zero_values)));
  {
    VALUE fsl_val = rb_hash_aref(options_hash, ID2SYM(id_field_size_limit));
    ctx->field_size_limit = NIL_P(fsl_val) ? 0 : NUM2LONG(fsl_val);
  }

  /* Numeric conversion */
  if (defer_value_transforms_to_ruby(options_hash)) {
    ctx->remove_zero_values = false; /* Ruby applies nil_values_matching first, then these */
  } else {
    VALUE numeric_keys = Qnil;
    parse_numeric_option(options_hash, &ctx->numeric_mode, &numeric_keys);
    /* Only the context refers to this Hash: RB_OBJ_WRITE tells the garbage collector about it. */
    RB_OBJ_WRITE(ctx_obj, &ctx->numeric_keys, numeric_keys);
  }
  ctx->decimal_precision = parse_decimal_precision(options_hash);

  /* quote_escaping → allow_escaped_quotes */
  VALUE quote_escaping_val = rb_hash_aref(options_hash, ID2SYM(id_quote_escaping));
  if (RB_TYPE_P(quote_escaping_val, T_SYMBOL)) {
    ctx->allow_escaped_quotes = (SYM2ID(quote_escaping_val) == id_backslash);
  }

  /* quote_boundary */
  VALUE quote_boundary_val = rb_hash_aref(options_hash, ID2SYM(id_quote_boundary));
  ctx->quote_boundary_standard = (RB_TYPE_P(quote_boundary_val, T_SYMBOL) &&
                                   SYM2ID(quote_boundary_val) == id_standard);

  /* Column filter bitmap */
  long headers_len = NIL_P(headers) ? 0 : RARRAY_LEN(headers);
  ctx->hash_capa = headers_len > 0 ? headers_len : 16;

  VALUE keep_cols_val = rb_hash_aref(options_hash, ID2SYM(id_keep_cols));
  if (keep_cols_val != Qfalse) {
    if (NIL_P(keep_cols_val)) {
      /* nil: reader.rb filter path — check _keep_bitmap, or fall back to deriving it. */
      VALUE prebuilt_bitmap = rb_hash_aref(options_hash, ID2SYM(id_keep_bitmap));
      if (RB_TYPE_P(prebuilt_bitmap, T_STRING)
          && headers_len > 0 && RSTRING_LEN(prebuilt_bitmap) >= headers_len) {
        ctx->keep_bitmap = (bool *)xmalloc((size_t)headers_len * sizeof(bool));
        ctx->keep_bitmap_len = headers_len;
        /* One byte per column in the String. Copied one by one, so the size of bool does not matter. */
        const char *bitmap_bytes = RSTRING_PTR(prebuilt_bitmap);
        for (long bi = 0; bi < headers_len; bi++) ctx->keep_bitmap[bi] = bitmap_bytes[bi] != 0;
        VALUE kec = rb_hash_aref(options_hash, ID2SYM(id_keep_extra_cols));
        ctx->keep_extra_columns = NIL_P(kec) ? true : RTEST(kec);
        VALUE exa = rb_hash_aref(options_hash, ID2SYM(id_early_exit_after_sym));
        ctx->early_exit_after = RB_INTEGER_TYPE_P(exa) ? NUM2LONG(exa) : -1;
        ctx->has_only = !ctx->keep_extra_columns;
      } else if (headers_len > 0 && headers_len <= 4096) {
        /* Last resort: derive from only_headers/except_headers directly. */
        VALUE only_hdrs  = rb_hash_aref(options_hash, ID2SYM(id_only_headers));
        VALUE except_hdrs = rb_hash_aref(options_hash, ID2SYM(id_except_headers));
        bool has_except  = RB_TYPE_P(except_hdrs, T_ARRAY) && RARRAY_LEN(except_hdrs) > 0;
        ctx->has_only    = RB_TYPE_P(only_hdrs,  T_ARRAY) && RARRAY_LEN(only_hdrs)  > 0;
        if (ctx->has_only || has_except) {
          ctx->keep_bitmap = (bool *)xmalloc((size_t)headers_len * sizeof(bool));
          ctx->keep_bitmap_len = headers_len;
          for (long bi = 0; bi < headers_len; bi++) {
            VALUE hdr = rb_ary_entry(headers, bi);
            ctx->keep_bitmap[bi] = ctx->has_only
              ? (rb_ary_includes(only_hdrs,  hdr) == Qtrue)
              : (rb_ary_includes(except_hdrs, hdr) != Qtrue);
          }
          ctx->keep_extra_columns = !ctx->has_only;
          bool strict = RTEST(rb_hash_aref(options_hash, ID2SYM(id_strict)));
          if (ctx->has_only && !strict) {
            for (long bi = headers_len - 1; bi >= 0; bi--) {
              if (ctx->keep_bitmap[bi]) { ctx->early_exit_after = bi; break; }
            }
          }
        }
      }
    } else if (RB_TYPE_P(keep_cols_val, T_ARRAY) && headers_len > 0 && headers_len <= 4096) {
      /* Backward-compat: _keep_cols Array from direct C API callers */
      ctx->keep_bitmap = (bool *)xmalloc((size_t)headers_len * sizeof(bool));
      ctx->keep_bitmap_len = headers_len;
      long prebuilt_len = RARRAY_LEN(keep_cols_val);
      for (long bi = 0; bi < headers_len; bi++) {
        ctx->keep_bitmap[bi] = bi < prebuilt_len ? RTEST(rb_ary_entry(keep_cols_val, bi)) : false;
      }
      VALUE only_hdrs = rb_hash_aref(options_hash, ID2SYM(id_only_headers));
      ctx->has_only = RB_TYPE_P(only_hdrs, T_ARRAY) && RARRAY_LEN(only_hdrs) > 0;
      ctx->keep_extra_columns = !ctx->has_only;
      bool strict = RTEST(rb_hash_aref(options_hash, ID2SYM(id_strict)));
      if (ctx->has_only && !strict) {
        for (long bi = headers_len - 1; bi >= 0; bi--) {
          if (ctx->keep_bitmap[bi]) { ctx->early_exit_after = bi; break; }
        }
      }
    }
  }
  /* else: _keep_cols == false — no filtering; keep_bitmap stays NULL */

  return ctx_obj;
}

/* ================================================================================
 * parse_line_to_hash_ctx_c(line, ctx) → [hash, data_size]
 *
 * High-performance variant of parse_line_to_hash_c that reads all loop-invariant
 * options from a pre-built ParseContext object instead of calling rb_hash_aref on
 * every row.  Eliminates ~10 rb_hash_aref calls per row from the critical path.
 *
 * ctx must be a ParseContext built by new_parse_context_c(headers, options_hash).
 * headers_len is re-read each call from RARRAY_LEN(ctx->headers) to handle extra
 * column growth without requiring a context rebuild.
 * ================================================================================ */
__attribute__((hot)) static VALUE rb_parse_line_to_hash_ctx(VALUE self, VALUE line, VALUE ctx_obj) {
  parse_context_t *ctx;
  TypedData_Get_Struct(ctx_obj, parse_context_t, &parse_context_type, ctx);

  /* ----------------------------------------
   * SECTION 1: Handle nil/invalid input
   * ---------------------------------------- */
  if (NIL_P(line)) {
    return return_parser_result(Qnil, 0);
  }

  if (RB_TYPE_P(line, T_STRING) != 1) {
    rb_raise(rb_eTypeError, "ERROR in SmarterCSV.parse_line_to_hash: line has to be a string or nil");
  }

  /* ----------------------------------------
   * SECTION 2: Read options from context (zero rb_hash_aref calls)
   * ----------------------------------------
   * All loop-invariant options are read directly from the pre-built struct.
   * No Hash lookups.  No Ruby object allocation.  Pure C struct field reads.
   */
  char *col_sepP          = ctx->col_sep_buf;
  long  col_sep_len       = (long)ctx->col_sep_len;
  char  quote_char_val    = ctx->quote_char_val;
  const char *prefix_str  = ctx->prefix_str;
  bool strip_ws            = ctx->strip_ws;
  bool remove_empty        = ctx->remove_empty;
  bool remove_empty_values = ctx->remove_empty_values;
  bool remove_zero_values  = ctx->remove_zero_values;
  int  numeric_mode        = ctx->numeric_mode;
  int  decimal_precision   = ctx->decimal_precision;
  VALUE numeric_keys       = ctx->numeric_keys;
  bool *keep_bitmap         = ctx->keep_bitmap;
  /* keep_bitmap is cached in the context (xmalloc'd once at construction, sized to the header count
   * THEN). @headers can grow in place as undeclared extra columns appear, so the live headers_len
   * (re-read each call below) may exceed the bitmap's length. Every keep_bitmap[] access in this
   * function MUST be bounded by keep_bitmap_len, never headers_len — indices past the bitmap are
   * extra columns and follow keep_extra_columns. Bounding by the grown headers_len was an
   * out-of-bounds heap read (the bug). The sibling rb_parse_line_to_hash safely uses headers_len
   * because it re-allocs its bitmap to headers_len on every call. */
  long  keep_bitmap_len     = ctx->keep_bitmap_len;
  bool  keep_extra_columns  = ctx->keep_extra_columns;
  long  early_exit_after    = ctx->early_exit_after;

  /* allow_escaped_quotes starts from context; per-line Opt #5 may downgrade it */
  bool allow_escaped_quotes    = ctx->allow_escaped_quotes;
  bool quote_boundary_standard = ctx->quote_boundary_standard;

  rb_encoding *encoding = rb_enc_get(line);
  char *startP = RSTRING_PTR(line);
  long  line_len = RSTRING_LEN(line);
  char *endP    = startP + line_len;
  char *p       = startP;

  /* Chomp: strip trailing row separator (pointer adjustment, no string mutation) */
  endP = chomp_row_sep(endP, line_len, ctx->row_sep_buf, (long)ctx->row_sep_len);

  /* Re-read headers_len each call to handle extra-column growth */
  long headers_len = NIL_P(ctx->headers) ? 0 : RARRAY_LEN(ctx->headers);
  VALUE headers    = ctx->headers;

  /* Check if line contains quote characters (per-line; cannot be precomputed) */
  bool has_quotes = (memchr(startP, quote_char_val, line_len) != NULL);

  bool did_early_exit = false;
  bool may_continue = false;

  /* ----------------------------------------
   * SECTION 3: Initialize hash and tracking variables
   * ---------------------------------------- */
  long hash_size     = headers_len > 0 ? headers_len : 16;
  long max_fields = line_len / (col_sep_len > 0 ? col_sep_len : 1) + 1; /* upper bound for the fields in this line */
  if (hash_size > max_fields) hash_size = max_fields;
  long element_count = 0;
  bool all_blank     = true;

  field_transform_opts xform = {
    .hash              = Qnil,
    .headers           = headers,
    .numeric_keys      = numeric_keys,
    .encoding          = encoding,
    .prefix_str        = prefix_str,
    .headers_len       = headers_len,
    .hash_capa         = hash_size,
    .numeric_mode      = numeric_mode,
    .decimal_precision = decimal_precision,
    .remove_empty_values = remove_empty_values,
    .field_size_limit    = ctx->field_size_limit,
    .remove_zero_values  = remove_zero_values,
  };

  /* ========================================
   * SECTION 4: FAST PATH - No quotes, single-char separator
   * Two sub-paths to avoid per-field overhead in the common case:
   *   (a) no filter + no early exit → pure memchr loop, zero extra branches
   *   (b) filter active             → bitmap/early-exit checks per field
   * ======================================== */
  if (endP == startP) {
    /* Empty line (after chomp) → zero fields, matching Ruby's "".split(col_sep, -1) == [].
     * Sections 6/7 then handle blank-row removal / nil-padding for ALL headers —
     * no column gets an empty string. */
  } else if (__builtin_expect(!has_quotes && col_sep_len == 1, 1)) {
    char sep      = *col_sepP;
    char *sep_pos = NULL;

    if (__builtin_expect(keep_bitmap == NULL && early_exit_after < 0, 1)) {
      /* --- (a) Common path: no column filter, no early exit --- */
      while ((sep_pos = memchr(p, sep, endP - p))) {
        long  field_len  = sep_pos - startP;
        char *trim_start;
        long trimmed_len = trim_field(startP, field_len, strip_ws, &trim_start);
        if (insert_field_into_hash(&xform, trim_start, trimmed_len, element_count, false, quote_char_val, encoding))
          all_blank = false;
        element_count++;
        p = sep_pos + 1; startP = p;
      }
      /* Process last field */
      {
        long  field_len  = endP - startP;
        char *trim_start;
        long trimmed_len = trim_field(startP, field_len, strip_ws, &trim_start);
        if (insert_field_into_hash(&xform, trim_start, trimmed_len, element_count, false, quote_char_val, encoding))
          all_blank = false;
        element_count++;
      }
    } else {
      /* --- (b) Filter path: column bitmap and/or early exit active --- */
      while ((sep_pos = memchr(p, sep, endP - p))) {
        long  field_len  = sep_pos - startP;
        char *trim_start;
        long trimmed_len = trim_field(startP, field_len, strip_ws, &trim_start);
        if (!keep_bitmap || (element_count < keep_bitmap_len ? keep_bitmap[element_count] : keep_extra_columns)) {
          if (insert_field_into_hash(&xform, trim_start, trimmed_len, element_count, false, quote_char_val, encoding))
            all_blank = false;
        } else if (all_blank && !skipped_field_is_blank(trim_start, trimmed_len)) {
          all_blank = false; /* a value in a column that is not kept: the row is not blank */
        }
        element_count++;
        if (early_exit_after >= 0 && element_count > early_exit_after) {
          did_early_exit = true;
          break;
        }
        p = sep_pos + 1; startP = p;
      }
      /* Process last field — skip on early exit */
      if (!did_early_exit) {
        long  field_len  = endP - startP;
        char *trim_start;
        long trimmed_len = trim_field(startP, field_len, strip_ws, &trim_start);
        if (!keep_bitmap || (element_count < keep_bitmap_len ? keep_bitmap[element_count] : keep_extra_columns)) {
          if (insert_field_into_hash(&xform, trim_start, trimmed_len, element_count, false, quote_char_val, encoding))
            all_blank = false;
        } else if (all_blank && !skipped_field_is_blank(trim_start, trimmed_len)) {
          all_blank = false; /* a value in a column that is not kept: the row is not blank */
        }
        element_count++;
      }
    }

  } else {
    /* ========================================
     * SECTION 5: SLOW PATH - Quoted fields or multi-char separator
     * ========================================
     * Quote escaping options are read from the context (no rb_hash_aref).
     * Opt #5: downgrade to RFC mode if backslash mode is requested but this
     * specific line contains no backslash — allows memchr skip-ahead inside quotes.
     */
    if (allow_escaped_quotes && !memchr(startP, '\\', endP - startP)) {
      allow_escaped_quotes = false;
    }

    char *row_sepP2    = (ctx->row_sep_len > 0) ? ctx->row_sep_buf : NULL;
    long  row_sep_len2 = (long)ctx->row_sep_len;

    long i;
    long backslash_count = 0;
    bool in_quotes     = false;
    bool col_sep_found = true;
    bool field_started = false;

    char sep_char_slow = *col_sepP;

    while (p < endP) {
      if (!in_quotes && *p == sep_char_slow && p + col_sep_len <= endP) {
        /* The full separator must fit before endP — a partial separator truncated
         * by end-of-line is field content, not a separator. */
        col_sep_found = true;
        for (i = 1; i < col_sep_len; i++) {
          if (*(p + i) != *(col_sepP + i)) { col_sep_found = false; break; }
        }
      } else {
        col_sep_found = false;
      }

      if (col_sep_found) {
        long  field_len  = p - startP;
        char *raw_field  = startP;

        extracted_field f = extract_field(raw_field, field_len, strip_ws, quote_char_val);

        if (!keep_bitmap || (element_count < keep_bitmap_len ? keep_bitmap[element_count] : keep_extra_columns)) {
          if (insert_field_into_hash(&xform, f.start, f.len, element_count, f.has_quotes, quote_char_val, encoding))
            all_blank = false;
        } else if (all_blank && !skipped_field_is_blank(f.start, f.len)) {
          all_blank = false; /* a value in a column that is not kept: the row is not blank */
        }
        element_count++;

        if (early_exit_after >= 0 && element_count > early_exit_after) {
          did_early_exit = true;
          may_continue = rest_may_continue(p + col_sep_len, endP, col_sepP, col_sep_len, row_sepP2, row_sep_len2, quote_char_val, allow_escaped_quotes, quote_boundary_standard, strip_ws);
          goto section5_done_ctx;
        }

        p += col_sep_len;
        startP = p;
        backslash_count = 0;
        field_started   = false;

      } else {
        /* Not at a separator (or inside quotes) — track quote state */

        /* RFC mode: memchr skip-ahead inside quoted fields (Opt #6) */
        if (!allow_escaped_quotes && in_quotes) {
          char *next_quote = (char *)memchr(p, quote_char_val, endP - p);
          if (!next_quote) { p = endP; continue; }
          p = next_quote;  /* fall through to quote-handling code */
        }

        /* Backslash mode: NEON scan-ahead to the next quote OR backslash (Opt #7). */
        if (allow_escaped_quotes && in_quotes) {
          const char *hit = scan_quote_or_backslash(p, endP, quote_char_val);
          if (hit != p) {
            backslash_count = 0;
            p = (char *)hit;
            if (p == endP) continue;  /* no quote/backslash before end → unclosed */
          }
        }

        if (allow_escaped_quotes && *p == '\\') {
          backslash_count++;
          if (__builtin_expect(quote_boundary_standard, 1) && !in_quotes) field_started = true;
        } else {
          if (*p == quote_char_val) {
            if (!allow_escaped_quotes || backslash_count % 2 == 0) {
              if (__builtin_expect(quote_boundary_standard, 1)) {
                if (in_quotes) {
                  if (p + 2 < endP && *(p + 1) == quote_char_val) {
                    /* RFC doubled quote inside a quoted field ("" → ").
                     * Give this precedence over the closing-quote check, but only
                     * when another byte follows the doubled pair.
                     *
                     * Compatibility note: we intentionally do NOT force terminal
                     * "" to be consumed here. SmarterCSV has a long-standing lenient
                     * behavior for malformed tails like ...\"" in :double_quotes mode:
                     * the final quote may still close the field instead of turning the
                     * row into an unclosed-quote error. Issue #334 needs doubled-quote
                     * precedence for ..."",... (more content follows), but we keep the
                     * historical leniency for terminal ..."". */
                    p++;
                  } else {
                    /* closing quote: only valid if followed by col_sep, row_sep, or end */
                    if (is_valid_close(p, endP, col_sepP, col_sep_len, row_sepP2, row_sep_len2)) {
                      in_quotes     = false;
                      field_started = true;
                    } else if (p + 2 == endP && *(p + 1) == quote_char_val) {
                      may_continue = true; /* the next quote closes the field */
                    }
                    /* else: quote inside quoted field → literal */
                  }
                } else if (!field_started) {
                  in_quotes     = true;   /* opening quote at field boundary */
                  field_started = true;
                }
                /* else: mid-field quote → treat as literal */
              } else {
                in_quotes = !in_quotes;
              }
            }
          } else if (__builtin_expect(quote_boundary_standard, 1) && !in_quotes) {
            if (strip_ws) {
              if (*p != ' ' && *p != '\t') {
                field_started = true;
              } else if (!field_started) {
                startP = p + 1;
              }
            } else {
              field_started = true;
            }
          }
          backslash_count = 0;
        }
        p++;
      }
    }

    section5_done_ctx:;
    /* Unclosed quote at end of line — signal multiline continuation */
    if (!did_early_exit && in_quotes) {
      return return_parser_result(Qnil, -1);
    }

    /* Process the last field — skip on early exit */
    if (!did_early_exit) {
      long  field_len  = endP - startP;
      char *raw_field  = startP;

      extracted_field f = extract_field(raw_field, field_len, strip_ws, quote_char_val);

      if (!keep_bitmap || (element_count < keep_bitmap_len ? keep_bitmap[element_count] : keep_extra_columns)) {
        if (insert_field_into_hash(&xform, f.start, f.len, element_count, f.has_quotes, quote_char_val, encoding))
          all_blank = false;
      } else if (all_blank && !skipped_field_is_blank(f.start, f.len)) {
        all_blank = false; /* a value in a column that is not kept: the row is not blank */
      }
      element_count++;
    }
  }

  /* ----------------------------------------
   * SECTION 6: Handle blank rows
   * ---------------------------------------- */
  if (all_blank) {
    if (remove_empty) {
      return return_line_result(Qnil, element_count, may_continue);
    }

    ensure_hash_allocated(&xform);
  } else if (!remove_empty) {
    ensure_hash_allocated(&xform); /* no hash yet when all values were removed as zeros */
  }

  /* ----------------------------------------
   * SECTION 7: Pad hash with nil for missing columns (conditional)
   * ---------------------------------------- */
  if (!remove_empty_values) {
    ensure_hash_allocated(&xform);
    for (long i = element_count; i < headers_len; i++) {
      if (!keep_bitmap || (i < keep_bitmap_len ? keep_bitmap[i] : keep_extra_columns)) {
        rb_hash_aset(xform.hash, rb_ary_entry(headers, i), Qnil);
      }
    }
  }

  /* ----------------------------------------
   * SECTION 8: Return result
   * ---------------------------------------- */
  return return_line_result(xform.hash, element_count, may_continue);
}

// Count quote characters in a line, optionally respecting backslash escapes.
// This is a performance optimization that replaces the Ruby each_char implementation
// which creates a new String object for every character in the line.
// For a 1000-char line, this eliminates ~1000 object allocations per line.
//
// When quote_escaping is :backslash, backslash-escaped quotes are not counted.
// When quote_escaping is :double_quotes (RFC 4180 mode), backslash has no special meaning.
// NOTE: col_sep is accepted but unused — kept for API consistency with parse functions.
static VALUE rb_count_quote_chars(VALUE self, VALUE line, VALUE quote_char, VALUE col_sep, VALUE allow_escaped_quotes_val) {
  if (NIL_P(line) || NIL_P(quote_char)) return INT2FIX(0);
  if (RSTRING_LEN(quote_char) == 0) return INT2FIX(0);

  char *str = RSTRING_PTR(line);
  long len = RSTRING_LEN(line);
  char qc = RSTRING_PTR(quote_char)[0];
  bool allow_escaped_quotes = RTEST(allow_escaped_quotes_val);

  long count = 0;

  if (allow_escaped_quotes) {
    bool escaped = false;

    for (long i = 0; i < len; i++) {
      if (str[i] == '\\' && !escaped) {
        escaped = true;
      } else {
        if (str[i] == qc && !escaped) {
          count++;
        }
        escaped = false;
      }
    }
  } else {
    // :double_quotes mode — backslash has no special meaning, just count quote chars
    for (long i = 0; i < len; i++) {
      if (str[i] == qc) {
        count++;
      }
    }
  }

  return LONG2FIX(count);
}

// Dual-counting for :auto quote_escaping mode.
// Returns [escaped_count, rfc_count] where:
//   escaped_count = quote chars not preceded by odd backslashes (backslash-aware)
//   rfc_count = all quote chars (backslash has no special meaning)
// NOTE: col_sep is accepted but unused — kept for API consistency with parse functions.
static VALUE rb_count_quote_chars_auto(VALUE self, VALUE line, VALUE quote_char, VALUE col_sep) {
  if (NIL_P(line) || NIL_P(quote_char)) {
    VALUE result = rb_ary_new_capa(2);
    rb_ary_push(result, INT2FIX(0));
    rb_ary_push(result, INT2FIX(0));
    return result;
  }
  if (RSTRING_LEN(quote_char) == 0) {
    VALUE result = rb_ary_new_capa(2);
    rb_ary_push(result, INT2FIX(0));
    rb_ary_push(result, INT2FIX(0));
    return result;
  }

  char *str = RSTRING_PTR(line);
  long len = RSTRING_LEN(line);
  char qc = RSTRING_PTR(quote_char)[0];

  long rfc_count = 0;
  long escaped_count = 0;
  bool escaped = false;

  for (long i = 0; i < len; i++) {
    if (str[i] == qc) {
      rfc_count++;
      if (!escaped) escaped_count++;
      escaped = false;
    } else if (str[i] == '\\') {
      escaped = !escaped;
    } else {
      escaped = false;
    }
  }

  VALUE result = rb_ary_new_capa(2);
  rb_ary_push(result, LONG2FIX(escaped_count));
  rb_ary_push(result, LONG2FIX(rfc_count));
  return result;
}

void Init_smarter_csv(void) {
  SmarterCSV = rb_const_get(rb_cObject, rb_intern("SmarterCSV"));
  eFieldSizeLimitExceeded = rb_const_get(SmarterCSV, rb_intern("FieldSizeLimitExceeded"));
  rb_gc_register_address(&eFieldSizeLimitExceeded);
  Parser = rb_const_get(SmarterCSV, rb_intern("Parser"));
  eMalformedCSVError = rb_const_get(SmarterCSV, rb_intern("MalformedCSV"));
  /* One shared empty string for all empty field values (avoids a String allocation per
   * empty field). It MUST be frozen — shared and mutable would mean mutating one empty
   * value silently changes every other one — and UTF-8, like Ruby's empty strings. */
  Qempty_string = rb_str_new_literal("");
  rb_enc_associate(Qempty_string, rb_utf8_encoding());
  rb_obj_freeze(Qempty_string);
  rb_gc_register_address(&Qempty_string);

  // Cache symbol IDs for fast options hash lookups
  id_col_sep = rb_intern("col_sep");
  id_quote_char = rb_intern("quote_char");
  id_row_sep = rb_intern("row_sep");
  id_missing_header_prefix = rb_intern("missing_header_prefix");
  id_strip_whitespace = rb_intern("strip_whitespace");
  id_remove_empty_hashes = rb_intern("remove_empty_hashes");
  id_remove_empty_values = rb_intern("remove_empty_values");
  id_quote_escaping = rb_intern("quote_escaping");
  id_convert_values_to_numeric = rb_intern("convert_values_to_numeric");
  id_remove_zero_values = rb_intern("remove_zero_values");
  id_nil_values_matching = rb_intern("nil_values_matching");
  id_field_size_limit = rb_intern("field_size_limit");
  id_only = rb_intern("only");
  id_except = rb_intern("except");
  id_quote_boundary = rb_intern("quote_boundary");
  id_only_headers   = rb_intern("only_headers");
  id_except_headers = rb_intern("except_headers");
  id_keep_cols          = rb_intern("_keep_cols");
  id_keep_bitmap        = rb_intern("_keep_bitmap");
  id_keep_extra_cols    = rb_intern("_keep_extra_cols");
  id_early_exit_after_sym = rb_intern("_early_exit_after");
  id_strict             = rb_intern("strict");
  id_backslash      = rb_intern("backslash");
  id_standard       = rb_intern("standard");
  id_decimal_precision = rb_intern("decimal_precision");
  id_float          = rb_intern("float");
  id_bigdecimal     = rb_intern("bigdecimal");
  id_BigDecimal     = rb_intern("BigDecimal"); /* Kernel#BigDecimal(); 'bigdecimal' is required in lib/smarter_csv.rb */

  rb_define_module_function(Parser, "parse_csv_line_c", rb_parse_csv_line, 9);
  rb_define_module_function(Parser, "count_quote_chars_c", rb_count_quote_chars, 4);
  rb_define_module_function(Parser, "count_quote_chars_auto_c", rb_count_quote_chars_auto, 3);
  rb_define_module_function(Parser, "zip_to_hash_c", rb_zip_to_hash, 2);
  rb_define_module_function(Parser, "parse_line_to_hash_c", rb_parse_line_to_hash, 3);
  rb_define_module_function(Parser, "new_parse_context_c", rb_new_parse_context, 2);
  rb_define_module_function(Parser, "parse_line_to_hash_ctx_c", rb_parse_line_to_hash_ctx, 2);
}
