/**
 * Copyright (c) 2009 Eric Wong (all bugs are Eric's fault)
 * Copyright (c) 2005 Zed A. Shaw
 * You can redistribute it and/or modify it under the same terms as Ruby 1.8 or
 * the GPLv2+ (GPLv3+ preferred)
 */
#include "ruby.h"
#include "ext_help.h"
#include <assert.h>
#include <string.h>
#include <sys/types.h>
#include "common_field_optimization.h"
#include "global_variables.h"
#include "c_util.h"
#include "epollexclusive.h"
#include "child_subreaper.h"

void init_pitchfork_httpdate(void);
void init_pitchfork_memory_page(VALUE);

#define UH_FL_CHUNKED  0x1
#define UH_FL_HASBODY  0x2
#define UH_FL_INBODY   0x4
#define UH_FL_HASTRAILER 0x8
#define UH_FL_INTRAILER 0x10
#define UH_FL_INCHUNK  0x20
#define UH_FL_REQEOF 0x40
#define UH_FL_KAVERSION 0x80
#define UH_FL_HASHEADER 0x100
#define UH_FL_TO_CLEAR 0x200
#define UH_FL_RESSTART 0x400 /* for check_client_connection */
#define UH_FL_HIJACK 0x800
#define UH_FL_HASCL 0x1000
#define UH_FL_EXECUTING 0x2000

/* all of these flags need to be set for keepalive to be supported */
#define UH_FL_KEEPALIVE (UH_FL_KAVERSION | UH_FL_REQEOF | UH_FL_HASHEADER)

static unsigned int MAX_HEADER_LEN = 1024 * (80 + 32); /* same as Mongrel */

/* keep this small for other servers (e.g. yahns) since every client has one */
struct http_parser {
  short cs; /* Ragel internal state (0..124) */
  unsigned short flags;
  unsigned int mark;
  unsigned int offset;
  union { /* these 2 fields don't nest */
    unsigned int field;
    unsigned int query;
  } start;
  struct {
    unsigned int field_len; /* only used during header/trailer processing */
    unsigned int dest_offset; /* only used during body processing */
  } s;
  VALUE buf;
  VALUE env;
  VALUE cont; /* Qfalse: unset, Qnil: ignored header, T_STRING: append */
  union {
    off_t content;
    off_t chunk;
  } len;
};

static ID id_set_backtrace, id_is_chunked_p;
static VALUE cHttpParser;

static void finalize_header(struct http_parser *hp);

static void parser_raise(VALUE klass, const char *msg)
{
  VALUE exc = rb_exc_new2(klass, msg);
  VALUE bt = rb_ary_new();

  rb_funcall(exc, id_set_backtrace, 1, bt);
  rb_exc_raise(exc);
}

static inline unsigned int ulong2uint(unsigned long n)
{
  unsigned int i = (unsigned int)n;

  if (sizeof(unsigned int) != sizeof(unsigned long)) {
    if ((unsigned long)i != n) {
      rb_raise(rb_eRangeError, "too large to be 32-bit uint: %lu", n);
    }
  }
  return i;
}

static inline VALUE hash_lookup_no_default(VALUE hash, VALUE key)
{
  VALUE val = rb_hash_lookup2(hash, key, Qundef);
  return val == Qundef ? Qnil : val;
}

static void check_not_executing(const struct http_parser *hp)
{
  if (hp->flags & UH_FL_EXECUTING)
    rb_raise(rb_eRuntimeError, "reentrant parser invocation");
}

#define REMAINING (unsigned long)(pe > p ? (pe - p) : 0)
static inline unsigned int safe_len(const char *buffer, const char *fpc, unsigned int at)
{
  unsigned int pos;
  if (fpc < buffer)
    parser_raise(eHttpParserError, "invalid parser position");
  pos = ulong2uint((unsigned long)(fpc - buffer));
  if (pos < at)
    parser_raise(eHttpParserError, "invalid parser offset");
  return pos - at;
}

#define LEN(AT, FPC) safe_len(buffer, (FPC), hp->AT)
#define MARK(M,FPC) (hp->M = ulong2uint((FPC) - buffer))
#define PTR_TO(F) (buffer + hp->F)
#define STR_NEW(M,FPC) str_new(PTR_TO(M), LEN(M, FPC))
#define STRIPPED_STR_NEW(M,FPC) stripped_str_new(PTR_TO(M), LEN(M, FPC))

#define HP_FL_TEST(hp,fl) ((hp)->flags & (UH_FL_##fl))
#define HP_FL_SET(hp,fl) ((hp)->flags |= (UH_FL_##fl))
#define HP_FL_UNSET(hp,fl) ((hp)->flags &= ~(UH_FL_##fl))
#define HP_FL_ALL(hp,fl) (HP_FL_TEST(hp, fl) == (UH_FL_##fl))

static int is_lws(char c)
{
  return (c == ' ' || c == '\t');
}

static inline VALUE str_new(const char *str, long len)
{
    VALUE rb_str = rb_str_new(str, len);
    /* The Rack spec states:
    > If the string values for CGI keys contain non-ASCII characters, they should use ASCII-8BIT encoding.
    If they are ASCII, only the server is free to encode them as it wishes.
    We chose to encode them as UTF-8 as any reasonable application would expect that today, and having the
    same encoding as literal strings makes for slightly faster comparisons.
    We'd like to also encode other strings that would be valid UTF-8 into UTF-8, but that would
    violate the spec, so we leave them in BINARY aka ASCII-8BIT. */
    if (rb_enc_str_asciionly_p(rb_str)) {
        RB_ENCODING_SET_INLINED(rb_str, rb_utf8_encindex());
    }
    return rb_str;
}

static inline VALUE stripped_str_new(const char *str, long len)
{
  long end;

  for (end = len - 1; end >= 0 && is_lws(str[end]); end--);

  return str_new(str, end + 1);
}

/*
 * handles values of the "Connection:" header, keepalive is implied
 * for HTTP/1.1 but needs to be explicitly enabled with HTTP/1.0
 * Additionally, we require GET/HEAD requests to support keepalive.
 */
static int mem_case_eq(const char *buf, size_t len, const char *lower_lit, size_t lit_len)
{
  size_t i;
  if (len != lit_len)
    return 0;
  for (i = 0; i < len; i++) {
    char c = buf[i];
    if (c >= 'A' && c <= 'Z')
      c |= 0x20;
    if (c != lower_lit[i])
      return 0;
  }
  return 1;
}

static void hp_keepalive_connection(struct http_parser *hp, VALUE val)
{
  const char *p = RSTRING_PTR(val);
  const char *end = p + RSTRING_LEN(val);
  int saw_keepalive = 0;

  while (p < end) {
    const char *comma = memchr(p, ',', (size_t)(end - p));
    const char *tok_end = comma ? comma : end;
    size_t tok_len;

    while (p < tok_end && is_lws(*p)) p++;
    while (tok_end > p && is_lws(tok_end[-1])) tok_end--;
    tok_len = (size_t)(tok_end - p);

    if (mem_case_eq(p, tok_len, "close", 5)) {
      HP_FL_UNSET(hp, KAVERSION);
      return;
    } else if (mem_case_eq(p, tok_len, "keep-alive", 10)) {
      saw_keepalive = 1;
    }
    p = comma ? comma + 1 : end;
  }

  if (saw_keepalive)
    HP_FL_SET(hp, KAVERSION);
}

static void
request_method(struct http_parser *hp, const char *ptr, size_t len)
{
  VALUE v = rb_str_new(ptr, len);

  rb_hash_aset(hp->env, g_request_method, v);
}

static void
http_version(struct http_parser *hp, const char *ptr, size_t len)
{
  VALUE v;

  HP_FL_SET(hp, HASHEADER);

  if (CONST_MEM_EQ("HTTP/1.1", ptr, len)) {
    /* HTTP/1.1 implies keepalive unless "Connection: close" is set */
    HP_FL_SET(hp, KAVERSION);
    v = g_http_11;
  } else if (CONST_MEM_EQ("HTTP/1.0", ptr, len)) {
    v = g_http_10;
  } else {
    v = rb_str_new(ptr, len);
  }
  rb_hash_aset(hp->env, g_server_protocol, v);
  rb_hash_aset(hp->env, g_http_version, v);
}

static void write_cont_value(struct http_parser *hp,
                             const char *buffer, const char *p)
{
  const char *vptr;
  long end;
  long len = LEN(mark, p);
  long cont_len;

  if (hp->cont == Qfalse)
     parser_raise(eHttpParserError, "invalid continuation line");
  if (NIL_P(hp->cont))
     return; /* we're ignoring this header (probably Host:) */

  Check_Type(hp->cont, T_STRING);
  assert(hp->mark > 0 && "impossible continuation line offset");

  if (len == 0)
    return;

  cont_len = RSTRING_LEN(hp->cont);
  vptr = PTR_TO(mark);

  for (end = len - 1; end >= 0 && is_lws(vptr[end]); end--);
  VALIDATE_MAX_LENGTH((size_t)cont_len + (cont_len > 0) + (size_t)(end + 1), FIELD_VALUE);
  if (cont_len > 0)
    rb_str_buf_cat(hp->cont, " ", 1);
  rb_str_buf_cat(hp->cont, vptr, end + 1);
}

static int is_chunked(VALUE v)
{
  /* common case first */
  if (STR_CSTR_CASE_EQ(v, "chunked"))
    return 1;

  /*
   * call Ruby function in pitchfork/http_parser.rb to deal with unlikely
   * comma-delimited case
   */
  return rb_funcall(cHttpParser, id_is_chunked_p, 1, v) != Qfalse;
}

static void write_value(VALUE self, struct http_parser *hp,
                        const char *buffer, const char *p)
{
  VALUE f;
  const char *raw_field = PTR_TO(start.field);
  char field[256];
  size_t i;
  VALUE target = hp->env;
  VALUE v;
  VALUE e;
  int in_trailer = HP_FL_TEST(hp, INTRAILER);
  int disallow_cont = 0;

  VALIDATE_MAX_LENGTH(hp->s.field_len, FIELD_NAME);
  if (hp->s.field_len > sizeof(field))
    parser_raise(eHttpParserError, MAX_FIELD_NAME_LENGTH_ERR);
  for (i = 0; i < hp->s.field_len; i++)
    field[i] = ascii_upcase(raw_field[i]);

  /* Reject ambiguous framing headers before normalizing dashes for Rack. */
  if (CONST_MEM_EQ("CONTENT_LENGTH", field, hp->s.field_len))
    parser_raise(eHttpParserError, "invalid Content-Length");
  if (CONST_MEM_EQ("TRANSFER_ENCODING", field, hp->s.field_len))
    parser_raise(eHttpParserError, "invalid Transfer-Encoding");

  if (memchr(field, '_', hp->s.field_len)) {
    VALIDATE_MAX_LENGTH(LEN(mark, p), FIELD_VALUE);
    RB_OBJ_WRITE(self, &hp->cont, Qnil);
    return;
  }

  for (i = 0; i < hp->s.field_len; i++)
    if (field[i] == '-')
      field[i] = '_';

  f = find_common_field(field, hp->s.field_len);

  VALIDATE_MAX_LENGTH(LEN(mark, p), FIELD_VALUE);
  if (in_trailer && (f == g_content_length ||
                     f == g_http_transfer_encoding || f == g_http_trailer))
    parser_raise(eHttpParserError, "invalid Trailer");

  v = LEN(mark, p) == 0 ? rb_str_buf_new(128) : STRIPPED_STR_NEW(mark, p);
  if (NIL_P(f)) {
    size_t flen = hp->s.field_len;

    VALIDATE_MAX_LENGTH(flen, FIELD_NAME);

    /*
     * ignore "Version" headers since they conflict with the HTTP_VERSION
     * rack env variable.
     */
    if (!in_trailer && CONST_MEM_EQ("VERSION", field, flen)) {
      RB_OBJ_WRITE(self, &hp->cont, Qnil);
      return;
    }
    f = uncommon_field(field, flen);
  } else if (!in_trailer && f == g_http_connection) {
    hp_keepalive_connection(hp, v);
    disallow_cont = 1;
  } else if (!in_trailer && f == g_content_length) {
    off_t cl;
    if (HP_FL_TEST(hp, HASCL))
      parser_raise(eHttpParserError, "Content-Length already set");
    cl = parse_length(RSTRING_PTR(v), RSTRING_LEN(v));
    if (cl < 0)
      parser_raise(eHttpParserError, "invalid Content-Length");
    HP_FL_SET(hp, HASCL);
    if (!HP_FL_TEST(hp, CHUNKED)) {
      hp->len.content = cl;
      if (cl != 0)
        HP_FL_SET(hp, HASBODY);
    }
    disallow_cont = 1;
  } else if (!in_trailer && f == g_http_transfer_encoding) {
    if (is_chunked(v)) {
      if (HP_FL_TEST(hp, CHUNKED))
        /*
         * RFC 7230 3.3.1:
         * A sender MUST NOT apply chunked more than once to a message body
         * (i.e., chunking an already chunked message is not allowed).
         */
        parser_raise(eHttpParserError, "Transfer-Encoding double chunked");

      HP_FL_SET(hp, CHUNKED);
      HP_FL_SET(hp, HASBODY);

      /* RFC 7230 3.3.3, 3: favor chunked if Content-Length exists */
      hp->len.content = 0;
    } else if (HP_FL_TEST(hp, CHUNKED)) {
      /*
       * RFC 7230 3.3.3, point 3 states:
       * If a Transfer-Encoding header field is present in a request and
       * the chunked transfer coding is not the final encoding, the
       * message body length cannot be determined reliably; the server
       * MUST respond with the 400 (Bad Request) status code and then
       * close the connection.
       */
      parser_raise(eHttpParserError, "invalid Transfer-Encoding");
    }
    disallow_cont = 1;
  } else if (!in_trailer && f == g_http_trailer) {
    HP_FL_SET(hp, HASTRAILER);
  } else {
    assert(TYPE(f) == T_STRING && "memoized object is not a string");
    assert_frozen(f);
  }

  if (in_trailer) {
    target = hash_lookup_no_default(hp->env, g_request_trailers);
    if (NIL_P(target)) {
      target = rb_hash_new();
      rb_hash_aset(hp->env, g_request_trailers, target);
    } else {
      Check_Type(target, T_HASH);
    }
  }

  e = hash_lookup_no_default(target, f);
  if (NIL_P(e)) {
    VALUE stored = rb_hash_aset(target, f, v);
    RB_OBJ_WRITE(self, &hp->cont, disallow_cont ? Qfalse : stored);
  } else if (!in_trailer && f == g_http_host) {
    /*
     * ignored, absolute URLs in REQUEST_URI take precedence over
     * the Host: header (ref: rfc 2616, section 5.2.1)
     */
    RB_OBJ_WRITE(self, &hp->cont, Qnil);
  } else {
    VALUE appended;
    Check_Type(e, T_STRING);
    rb_str_buf_cat(e, ",", 1);
    appended = rb_str_buf_append(e, v);
    RB_OBJ_WRITE(self, &hp->cont, disallow_cont ? Qfalse : appended);
  }
}

static size_t copy_chunk_data(struct http_parser *hp, const char *p, const char *pe)
{
  size_t nr, capa;

  if (!RB_TYPE_P(hp->cont, T_STRING) || hp->len.chunk < 0 || p > pe) {
    hp->cs = 0;
    parser_raise(eHttpParserError, "Invalid HTTP format, parsing fails.");
  }
  nr = MIN((size_t)hp->len.chunk, (size_t)(pe - p));
  if (nr > 0) {
    capa = rb_str_capacity(hp->cont);
    if ((size_t)hp->s.dest_offset > capa || nr > capa - (size_t)hp->s.dest_offset)
      rb_raise(rb_eRuntimeError, "destination buffer overflow");
    memcpy(RSTRING_PTR(hp->cont) + hp->s.dest_offset, p, nr);
    hp->s.dest_offset = ulong2uint((unsigned long)hp->s.dest_offset + nr);
    hp->len.chunk -= (off_t)nr;
  }
  return nr;
}

/** Machine **/

%%{
  machine http_parser;
  alphtype unsigned char;
  getkey (unsigned char)*p;

  action mark {MARK(mark, fpc); }

  action start_field { MARK(start.field, fpc); }
  action upcase_field { upcase_char(deconst(fpc)); }
  action downcase_char { downcase_char(deconst(fpc)); }
  action write_field { hp->s.field_len = LEN(start.field, fpc); }
  action start_value { MARK(mark, fpc); }
  action write_value { write_value(self, hp, buffer, fpc); }
  action write_cont_value { write_cont_value(hp, buffer, fpc); }
  action request_method { request_method(hp, PTR_TO(mark), LEN(mark, fpc)); }
  action scheme {
    rb_hash_aset(hp->env, g_rack_url_scheme, LEN(mark, fpc) == 5 ? g_https : g_http);
  }
  action host { rb_hash_aset(hp->env, g_http_host, STR_NEW(mark, fpc)); }
  action request_uri {
    VALUE str;

    VALIDATE_MAX_URI_LENGTH(LEN(mark, fpc), REQUEST_URI);
    str = rb_hash_aset(hp->env, g_request_uri, STR_NEW(mark, fpc));

    if (STR_CSTR_EQ(str, "*")) {
      rb_hash_aset(hp->env, g_path_info, str);
    }
  }
  action fragment {
    VALIDATE_MAX_URI_LENGTH(LEN(mark, fpc), FRAGMENT);
    rb_hash_aset(hp->env, g_fragment, STR_NEW(mark, fpc));
  }
  action start_query {MARK(start.query, fpc); }
  action query_string {
    VALIDATE_MAX_URI_LENGTH(LEN(start.query, fpc), QUERY_STRING);
    rb_hash_aset(hp->env, g_query_string, STR_NEW(start.query, fpc));
  }
  action http_version { http_version(hp, PTR_TO(mark), LEN(mark, fpc)); }
  action request_path {
    VALUE val;

    VALIDATE_MAX_URI_LENGTH(LEN(mark, fpc), REQUEST_PATH);
    val = rb_hash_aset(hp->env, g_request_path, STR_NEW(mark, fpc));

    rb_hash_aset(hp->env, g_path_info, val);
  }
  action add_to_chunk_size {
    hp->len.chunk = step_incr(hp->len.chunk, fc, 16);
    if (hp->len.chunk < 0) {
      hp->cs = http_parser_error;
      hp->len.chunk = 0;
      parser_raise(eHttpParserError, "invalid chunk size");
    }
  }
  action header_done {
    finalize_header(hp);

    cs = http_parser_first_final;
    if (HP_FL_TEST(hp, HASBODY)) {
      HP_FL_SET(hp, INBODY);
      if (HP_FL_TEST(hp, CHUNKED))
        cs = http_parser_en_ChunkedBody;
    } else {
      HP_FL_SET(hp, REQEOF);
      assert(!HP_FL_TEST(hp, CHUNKED) && "chunked encoding without body!");
    }
    /*
     * go back to Ruby so we can call the Rack application, we'll reenter
     * the parser iff the body needs to be processed.
     */
    goto post_exec;
  }

  action end_trailers {
    cs = http_parser_first_final;
    goto post_exec;
  }

  action end_chunked_body {
    HP_FL_SET(hp, INTRAILER);
    RB_OBJ_WRITE(self, &hp->cont, Qfalse);
    cs = http_parser_en_Trailers;
    ++p;
    assert(p <= pe && "buffer overflow after chunked body");
    goto post_exec;
  }

  action skip_chunk_data {
  skip_chunk_data_hack: {
    size_t nr;
    if (hp->len.chunk < 0) {
      hp->cs = http_parser_error;
      hp->len.chunk = 0;
      parser_raise(eHttpParserError, "invalid chunk size");
    }
    nr = copy_chunk_data(hp, fpc, pe);
    p += nr;
    assert(hp->len.chunk >= 0 && "negative chunk length");
    if ((size_t)hp->len.chunk > REMAINING) {
      HP_FL_SET(hp, INCHUNK);
      goto post_exec;
    } else {
      fhold;
      fgoto chunk_end;
    }
  }}

  include pitchfork_http_common "pitchfork_http_common.rl";
}%%

/** Data **/
%% write data;

static void http_parser_init(struct http_parser *hp)
{
  int cs = 0;
  hp->flags = 0;
  hp->mark = 0;
  hp->offset = 0;
  hp->start.field = 0;
  hp->s.field_len = 0;
  hp->s.dest_offset = 0;
  hp->len.content = 0;
  hp->cont = Qfalse; /* zero on MRI, should be optimized away by above */
  %% write init;
  hp->cs = (short)cs;
}

/** exec **/
static void
http_parser_execute(VALUE self, struct http_parser *hp, const char *buffer, size_t len)
{
  const char *p, *pe;
  int cs = hp->cs;
  size_t off = hp->offset;

  if (cs == http_parser_first_final)
    return;

  if (off > len) {
    hp->cs = http_parser_error;
    hp->offset = 0;
    parser_raise(eHttpParserError, "offset past end of buffer");
  }

  p = buffer+off;
  pe = buffer+len;

  assert((void *)(pe - p) == (void *)(len - off) &&
         "pointers aren't same distance");

  if (HP_FL_TEST(hp, INCHUNK)) {
    HP_FL_UNSET(hp, INCHUNK);
    goto skip_chunk_data_hack;
  }
  %% write exec;
post_exec: /* "_out:" also goes here */
  if (hp->cs != http_parser_error)
    hp->cs = (short)cs;
  if (p < buffer || p > pe) {
    hp->cs = http_parser_error;
    hp->offset = 0;
    parser_raise(eHttpParserError, "buffer overflow after parsing execute");
  }
  hp->offset = ulong2uint((unsigned long)(p - buffer));

  assert(p <= pe && "buffer overflow after parsing execute");
  assert(hp->offset <= len && "offset longer than length");
}

struct parser_exec_args {
  VALUE self;
  VALUE data;
  struct http_parser *hp;
  int locked;
};

static VALUE http_parser_execute_body(VALUE ptr)
{
  struct parser_exec_args *args = (struct parser_exec_args *)ptr;
  http_parser_execute(args->self, args->hp, RSTRING_PTR(args->data), (size_t)RSTRING_LEN(args->data));
  return Qnil;
}

static VALUE http_parser_execute_ensure(VALUE ptr)
{
  struct parser_exec_args *args = (struct parser_exec_args *)ptr;
  if (args->locked)
    rb_str_unlocktmp(args->data);
  HP_FL_UNSET(args->hp, EXECUTING);
  return Qnil;
}

static void http_parser_execute_locked(VALUE self, struct http_parser *hp, VALUE data)
{
  struct parser_exec_args args;
  check_not_executing(hp);
  args.self = self;
  args.data = data;
  args.hp = hp;
  args.locked = 0;
  if (!OBJ_FROZEN(data)) {
    rb_str_locktmp(data);
    args.locked = 1;
  }
  HP_FL_SET(hp, EXECUTING);
  rb_ensure(http_parser_execute_body, (VALUE)&args, http_parser_execute_ensure, (VALUE)&args);
  RB_GC_GUARD(data);
}

static void hp_mark(void *ptr)
{
  struct http_parser *hp = ptr;

  rb_gc_mark(hp->buf);
  rb_gc_mark(hp->env);
  rb_gc_mark(hp->cont);
}

static size_t hp_memsize(const void *ptr)
{
  return sizeof(struct http_parser);
}

static const rb_data_type_t hp_type = {
    .wrap_struct_name = "pitchfork_http_parser",
    .function = {
        .dmark = hp_mark,
        .dfree = RUBY_TYPED_DEFAULT_FREE,
        .dsize = hp_memsize,
    },
    .flags = RUBY_TYPED_FREE_IMMEDIATELY | RUBY_TYPED_WB_PROTECTED
};

static struct http_parser *data_get(VALUE self)
{
  struct http_parser *hp;

  TypedData_Get_Struct(self, struct http_parser, &hp_type, hp);
  assert(hp && "failed to extract http_parser struct");
  return hp;
}

/*
 * set rack.url_scheme to "https" or "http", no others are allowed by Rack
 * this resembles the Rack::Request#scheme method as of rack commit
 * 35bb5ba6746b5d346de9202c004cc926039650c7
 */
static void set_url_scheme(VALUE env, VALUE *server_port)
{
  VALUE scheme = hash_lookup_no_default(env, g_rack_url_scheme);

  if (NIL_P(scheme)) {
    /*
     * would anybody be horribly opposed to removing the X-Forwarded-SSL
     * and X-Forwarded-Proto handling from this parser?  We've had it
     * forever and nobody has said anything against it, either.
     * Anyways, please send comments to our public mailing list:
     * pitchfork-public@yhbt.net (no HTML mail, no subscription necessary)
     */
    scheme = hash_lookup_no_default(env, g_http_x_forwarded_ssl);
    if (!NIL_P(scheme))
      Check_Type(scheme, T_STRING);
    if (!NIL_P(scheme) && STR_CSTR_EQ(scheme, "on")) {
      *server_port = g_port_443;
      scheme = g_https;
    } else {
      scheme = hash_lookup_no_default(env, g_http_x_forwarded_proto);
      if (NIL_P(scheme)) {
        scheme = g_http;
      } else {
        long len;
        const char *ptr;
        Check_Type(scheme, T_STRING);
        len = RSTRING_LEN(scheme);
        ptr = RSTRING_PTR(scheme);
        if (len >= 5 && !memcmp(ptr, "https", 5) &&
            (len == 5 || ptr[5] == ',' || is_lws(ptr[5]))) {
          if (len != 5)
            scheme = g_https;
          *server_port = g_port_443;
        } else {
          scheme = g_http;
        }
      }
    }
    rb_hash_aset(env, g_rack_url_scheme, scheme);
  } else {
    Check_Type(scheme, T_STRING);
    if (STR_CSTR_EQ(scheme, "https")) {
      *server_port = g_port_443;
    } else {
      assert(*server_port == g_port_80 && "server_port not set");
    }
  }
}

/*
 * Parse and set the SERVER_NAME and SERVER_PORT variables
 * Not supporting X-Forwarded-Host/X-Forwarded-Port in here since
 * anybody who needs them is using an unsupported configuration and/or
 * incompetent.  Rack::Request will handle X-Forwarded-{Port,Host} just
 * fine.
 */
static void set_server_vars(VALUE env, VALUE *server_port)
{
  VALUE server_name = g_localhost;
  VALUE host = hash_lookup_no_default(env, g_http_host);

  if (!NIL_P(host)) {
    char *host_ptr;
    long host_len;
    Check_Type(host, T_STRING);
    host_ptr = RSTRING_PTR(host);
    host_len = RSTRING_LEN(host);
    char *colon;

    if (*host_ptr == '[') { /* ipv6 address format */
      char *rbracket = memchr(host_ptr + 1, ']', host_len - 1);

      if (rbracket)
        colon = (rbracket[1] == ':') ? rbracket + 1 : NULL;
      else
        colon = memchr(host_ptr + 1, ':', host_len - 1);
    } else {
      colon = memchr(host_ptr, ':', host_len);
    }

    if (colon) {
      long port_start = colon - host_ptr + 1;

      server_name = rb_str_substr(host, 0, colon - host_ptr);
      if ((host_len - port_start) > 0)
        *server_port = rb_str_substr(host, port_start, host_len);
    } else {
      server_name = host;
    }
  }
  rb_hash_aset(env, g_server_name, server_name);
  rb_hash_aset(env, g_server_port, *server_port);
}

static void finalize_header(struct http_parser *hp)
{
  VALUE server_port = g_port_80;

  hp->cont = Qfalse;
  hp->s.dest_offset = 0;
  set_url_scheme(hp->env, &server_port);
  set_server_vars(hp->env, &server_port);

  if (!HP_FL_TEST(hp, HASHEADER))
    rb_hash_aset(hp->env, g_server_protocol, g_http_09);

  /* rack requires QUERY_STRING */
  if (NIL_P(hash_lookup_no_default(hp->env, g_query_string)))
    rb_hash_aset(hp->env, g_query_string, rb_str_new(NULL, 0));
}

static VALUE HttpParser_alloc(VALUE klass)
{
  struct http_parser *hp;
  VALUE obj = TypedData_Make_Struct(klass, struct http_parser, &hp_type, hp);

  http_parser_init(hp);
  hp->buf = Qnil;
  hp->env = Qnil;
  return obj;
}

#ifndef HAVE_RB_HASH_NEW_CAPA
static inline VALUE rb_hash_new_capa(long capa) {
    return rb_hash_new();
}
#endif

/**
 * call-seq:
 *    parser.new => parser
 *
 * Creates a new parser.
 */
static VALUE HttpParser_init(VALUE self)
{
  struct http_parser *hp = data_get(self);

  check_not_executing(hp);
  http_parser_init(hp);
  RB_OBJ_WRITE(self, &hp->buf, rb_str_new(NULL, 0));
  RB_OBJ_WRITE(self, &hp->env, rb_hash_new_capa(32)); // Even the simplest request will have 10 keys

  return self;
}

/**
 * call-seq:
 *    parser.clear => parser
 *
 * Resets the parser to it's initial state so that you can reuse it
 * rather than making new ones.
 */
static VALUE HttpParser_clear(VALUE self)
{
  struct http_parser *hp = data_get(self);

  check_not_executing(hp);
  /* we can't safely reuse .buf and .env if hijacked */
  if (HP_FL_TEST(hp, HIJACK) || !RB_TYPE_P(hp->env, T_HASH) || !RB_TYPE_P(hp->buf, T_STRING))
    return HttpParser_init(self);

  http_parser_init(hp);
  rb_hash_clear(hp->env);

  return self;
}

static void advance_str(VALUE str, off_t nr)
{
  long len = RSTRING_LEN(str);

  if (len == 0)
    return;

  if (nr < 0 || nr > len)
    parser_raise(eHttpParserError, "trying to advance past end of buffer");

  rb_str_modify(str);

  assert(nr <= len && "trying to advance past end of buffer");
  len -= nr;
  if (len > 0) /* unlikely, len is usually 0 */
    memmove(RSTRING_PTR(str), RSTRING_PTR(str) + nr, len);
  rb_str_set_len(str, len);
}

/**
 * call-seq:
 *   parser.content_length => nil or Integer
 *
 * Returns the number of bytes left to run through HttpParser#filter_body.
 * This will initially be the value of the "Content-Length" HTTP header
 * after header parsing is complete and will decrease in value as
 * HttpParser#filter_body is called for each chunk.  This should return
 * zero for requests with no body.
 *
 * This will return nil on "Transfer-Encoding: chunked" requests.
 */
static VALUE HttpParser_content_length(VALUE self)
{
  struct http_parser *hp = data_get(self);

  return HP_FL_TEST(hp, CHUNKED) ? Qnil : OFFT2NUM(hp->len.content);
}

/**
 * Document-method: parse
 * call-seq:
 *    parser.parse => env or nil
 *
 * Takes a Hash and a String of data, parses the String of data filling
 * in the Hash returning the Hash if parsing is finished, nil otherwise
 * When returning the env Hash, it may modify data to point to where
 * body processing should begin.
 *
 * Raises HttpParserError if there are parsing errors.
 */
static VALUE HttpParser_parse(VALUE self)
{
  struct http_parser *hp = data_get(self);
  VALUE data;

  check_not_executing(hp);
  if (HP_FL_TEST(hp, TO_CLEAR))
    HttpParser_clear(self);
  data = hp->buf;

  if (HP_FL_TEST(hp, INCHUNK) ||
      (HP_FL_TEST(hp, INBODY) && HP_FL_TEST(hp, CHUNKED) && !HP_FL_TEST(hp, INTRAILER)))
    parser_raise(eHttpParserError, "cannot parse headers while reading chunked body");

  Check_Type(data, T_STRING);
  Check_Type(hp->env, T_HASH);
  http_parser_execute_locked(self, hp, data);
  if (hp->offset > MAX_HEADER_LEN) {
    hp->cs = http_parser_error;
    hp->offset = 0;
    parser_raise(e413, "HTTP header is too large");
  }

  if (hp->cs == http_parser_first_final ||
      hp->cs == http_parser_en_ChunkedBody) {
    off_t adv = (off_t)hp->offset;
    if (adv < RSTRING_LEN(data))
      adv += 1;
    hp->offset = 0;
    advance_str(data, adv);
    if (HP_FL_TEST(hp, INTRAILER))
      HP_FL_SET(hp, REQEOF);

    return hp->env;
  }

  if (hp->cs == http_parser_error)
    parser_raise(eHttpParserError, "Invalid HTTP format, parsing fails.");

  return Qnil;
}

/**
 * Document-method: parse
 * call-seq:
 *    parser.add_parse(buffer) => env or nil
 *
 * adds the contents of +buffer+ to the internal buffer and attempts to
 * continue parsing.  Returns the +env+ Hash on success or nil if more
 * data is needed.
 *
 * Raises HttpParserError if there are parsing errors.
 */
static VALUE HttpParser_add_parse(VALUE self, VALUE buffer)
{
  struct http_parser *hp = data_get(self);

  check_not_executing(hp);
  Check_Type(hp->buf, T_STRING);
  Check_Type(buffer, T_STRING);
  rb_str_buf_append(hp->buf, buffer);

  return HttpParser_parse(self);
}

/**
 * Document-method: trailers
 * call-seq:
 *    parser.trailers(req, data) => req or nil
 *
 * This is an alias for HttpParser#headers
 */

/**
 * Document-method: headers
 */
static VALUE HttpParser_headers(VALUE self, VALUE env, VALUE buf)
{
  struct http_parser *hp = data_get(self);

  check_not_executing(hp);
  Check_Type(env, T_HASH);
  Check_Type(buf, T_STRING);
  RB_OBJ_WRITE(self, &hp->buf, buf);
  RB_OBJ_WRITE(self, &hp->env, env);

  return HttpParser_parse(self);
}

static int chunked_eof(struct http_parser *hp)
{
  return ((hp->cs == http_parser_first_final) || HP_FL_TEST(hp, INTRAILER));
}

/**
 * call-seq:
 *    parser.body_eof? => true or false
 *
 * Detects if we're done filtering the body or not.  This can be used
 * to detect when to stop calling HttpParser#filter_body.
 */
static VALUE HttpParser_body_eof(VALUE self)
{
  struct http_parser *hp = data_get(self);

  if (HP_FL_TEST(hp, CHUNKED))
    return chunked_eof(hp) ? Qtrue : Qfalse;

  return hp->len.content == 0 ? Qtrue : Qfalse;
}

/**
 * call-seq:
 *    parser.keepalive? => true or false
 *
 * This should be used to detect if a request can really handle
 * keepalives and pipelining.  Currently, the rules are:
 *
 * 1. MUST be a GET or HEAD request
 * 2. MUST be HTTP/1.1 +or+ HTTP/1.0 with "Connection: keep-alive"
 * 3. MUST NOT have "Connection: close" set
 */
static VALUE HttpParser_keepalive(VALUE self)
{
  struct http_parser *hp = data_get(self);

  return HP_FL_ALL(hp, KEEPALIVE) ? Qtrue : Qfalse;
}

/**
 * call-seq:
 *    parser.next? => true or false
 *
 * Exactly like HttpParser#keepalive?, except it will reset the internal
 * parser state on next parse if it returns true.
 */
static VALUE HttpParser_next(VALUE self)
{
  struct http_parser *hp = data_get(self);

  if (HP_FL_ALL(hp, KEEPALIVE)) {
    HP_FL_SET(hp, TO_CLEAR);
    return Qtrue;
  }
  return Qfalse;
}

/**
 * call-seq:
 *    parser.headers? => true or false
 *
 * This should be used to detect if a request has headers (and if
 * the response will have headers as well).  HTTP/0.9 requests
 * should return false, all subsequent HTTP versions will return true
 */
static VALUE HttpParser_has_headers(VALUE self)
{
  struct http_parser *hp = data_get(self);

  return HP_FL_TEST(hp, HASHEADER) ? Qtrue : Qfalse;
}

static VALUE HttpParser_buf(VALUE self)
{
  return data_get(self)->buf;
}

static VALUE HttpParser_env(VALUE self)
{
  return data_get(self)->env;
}

static VALUE HttpParser_hijacked_bang(VALUE self)
{
  struct http_parser *hp = data_get(self);

  HP_FL_SET(hp, HIJACK);

  return self;
}

/**
 * call-seq:
 *    parser.filter_body(dst, src) => nil/src
 *
 * Takes a String of +src+, will modify data if dechunking is done.
 * Returns +nil+ if there is more data left to process.  Returns
 * +src+ if body processing is complete. When returning +src+,
 * it may modify +src+ so the start of the string points to where
 * the body ended so that trailer processing can begin.
 *
 * Raises HttpParserError if there are dechunking errors.
 * Basically this is a glorified memcpy(3) that copies +src+
 * into +buf+ while filtering it through the dechunker.
 */
static VALUE HttpParser_filter_body(VALUE self, VALUE dst, VALUE src)
{
  struct http_parser *hp = data_get(self);
  long srclen;

  check_not_executing(hp);
  StringValue(dst);
  Check_Type(src, T_STRING);
  if (dst == src)
    rb_raise(rb_eArgError, "dst and src must be different strings");
  srclen = RSTRING_LEN(src);

  if (HP_FL_TEST(hp, CHUNKED)) {
    if (!HP_FL_TEST(hp, INBODY))
      parser_raise(eHttpParserError, "cannot filter body before headers are complete");
    if (!chunked_eof(hp)) {
      unsigned int consumed;

      /* Ensure src is mutable before mutating chunked parser state (INCHUNK/offset). */
      if (srclen > 0)
        rb_str_modify(src);
      rb_str_modify(dst);
      rb_str_set_len(dst, 0);
      if (hp->cs == http_parser_error || hp->len.chunk < 0) {
        hp->cs = http_parser_error;
        hp->len.chunk = 0;
        hp->offset = 0;
        parser_raise(eHttpParserError, "Invalid HTTP format, parsing fails.");
      }
      rb_str_modify_expand(dst, srclen); /* we can never copy more than srclen bytes */

      hp->s.dest_offset = 0;
      RB_OBJ_WRITE(self, &hp->cont, dst);
      RB_OBJ_WRITE(self, &hp->buf, src);
      http_parser_execute_locked(self, hp, src);
      consumed = hp->offset;
      hp->offset = 0;
      hp->cont = Qfalse;
      if (hp->cs == http_parser_error) {
        parser_raise(eHttpParserError, "Invalid HTTP format, parsing fails.");
      }

      if (hp->s.dest_offset > consumed || (size_t)hp->s.dest_offset > rb_str_capacity(dst))
        rb_raise(rb_eRuntimeError, "destination buffer overflow");
      /*
       * set the decoded length before advance_str can allocate: GC
       * compaction may re-embed dst and only copies its logical length
       */
      rb_str_set_len(dst, hp->s.dest_offset);
      advance_str(src, consumed);

      if (RSTRING_LEN(dst) == 0 && chunked_eof(hp)) {
        assert(hp->len.chunk == 0 && "chunk at EOF but more to parse");
      } else {
        src = Qnil;
      }
    }
  } else {
    /* no need to enter the Ragel machine for unchunked transfers */
    assert(hp->len.content >= 0 && "negative Content-Length");
    if (hp->len.content > 0) {
      long nr = MIN(srclen, hp->len.content);

      if (srclen > 0)
        rb_str_modify(src);
      rb_str_modify(dst);
      rb_str_resize(dst, nr);
      /*
       * using rb_str_replace() to avoid memcpy() doesn't help in
       * most cases because a GC-aware programmer will pass an explicit
       * buffer to env["rack.input"].read and reuse the buffer in a loop.
       * This causes copy-on-write behavior to be triggered anyways
       * when the +src+ buffer is modified (when reading off the socket).
       */
      RB_OBJ_WRITE(self, &hp->buf, src);
      memcpy(RSTRING_PTR(dst), RSTRING_PTR(src), nr);
      hp->len.content -= nr;
      if (hp->len.content == 0) {
        HP_FL_SET(hp, REQEOF);
        hp->cs = http_parser_first_final;
      }
      advance_str(src, nr);
      src = Qnil;
    }
  }
  hp->offset = 0; /* for trailer parsing */
  return src;
}

static VALUE HttpParser_rssset(VALUE self, VALUE boolean)
{
  struct http_parser *hp = data_get(self);

  if (RTEST(boolean))
    HP_FL_SET(hp, RESSTART);
  else
    HP_FL_UNSET(hp, RESSTART);

  return boolean; /* ignored by Ruby anyways */
}

static VALUE HttpParser_rssget(VALUE self)
{
  struct http_parser *hp = data_get(self);

  return HP_FL_TEST(hp, RESSTART) ? Qtrue : Qfalse;
}

#define SET_GLOBAL(var,str) do { \
  var = find_common_field(str, sizeof(str) - 1); \
  assert(!NIL_P(var) && "missed global field"); \
} while (0)

RUBY_FUNC_EXPORTED void Init_pitchfork_http(void)
{
  VALUE mPitchfork;

  mPitchfork = rb_define_module("Pitchfork");
  cHttpParser = rb_define_class_under(mPitchfork, "HttpParser", rb_cObject);
  eHttpParserError =
         rb_define_class_under(mPitchfork, "HttpParserError", rb_eIOError);
  e413 = rb_define_class_under(mPitchfork, "RequestEntityTooLargeError",
                               eHttpParserError);
  e414 = rb_define_class_under(mPitchfork, "RequestURITooLongError",
                               eHttpParserError);

  id_uminus = rb_intern("-@");
  init_globals();
  rb_define_alloc_func(cHttpParser, HttpParser_alloc);
  rb_undef_method(cHttpParser, "initialize_copy");
  rb_define_method(cHttpParser, "initialize", HttpParser_init, 0);
  rb_define_method(cHttpParser, "clear", HttpParser_clear, 0);
  rb_define_method(cHttpParser, "parse", HttpParser_parse, 0);
  rb_define_method(cHttpParser, "add_parse", HttpParser_add_parse, 1);
  rb_define_method(cHttpParser, "headers", HttpParser_headers, 2);
  rb_define_method(cHttpParser, "trailers", HttpParser_headers, 2);
  rb_define_method(cHttpParser, "filter_body", HttpParser_filter_body, 2);
  rb_define_method(cHttpParser, "content_length", HttpParser_content_length, 0);
  rb_define_method(cHttpParser, "body_eof?", HttpParser_body_eof, 0);
  rb_define_method(cHttpParser, "keepalive?", HttpParser_keepalive, 0);
  rb_define_method(cHttpParser, "headers?", HttpParser_has_headers, 0);
  rb_define_method(cHttpParser, "next?", HttpParser_next, 0);
  rb_define_method(cHttpParser, "buf", HttpParser_buf, 0);
  rb_define_method(cHttpParser, "env", HttpParser_env, 0);
  rb_define_method(cHttpParser, "hijacked!", HttpParser_hijacked_bang, 0);
  rb_define_method(cHttpParser, "response_start_sent=", HttpParser_rssset, 1);
  rb_define_method(cHttpParser, "response_start_sent", HttpParser_rssget, 0);

  /*
   * The maximum size a single chunk when using chunked transfer encoding.
   * This is only a theoretical maximum used to detect errors in clients,
   * it is highly unlikely to encounter clients that send more than
   * several kilobytes at once.
   */
  rb_define_const(cHttpParser, "CHUNK_MAX", OFFT2NUM(UH_OFF_T_MAX));

  /*
   * The maximum size of the body as specified by Content-Length.
   * This is only a theoretical maximum, the actual limit is subject
   * to the limits of the file system used for +Dir.tmpdir+.
   */
  rb_define_const(cHttpParser, "LENGTH_MAX", OFFT2NUM(UH_OFF_T_MAX));

  init_common_fields();
  SET_GLOBAL(g_http_host, "HOST");
  SET_GLOBAL(g_http_trailer, "TRAILER");
  SET_GLOBAL(g_http_transfer_encoding, "TRANSFER_ENCODING");
  SET_GLOBAL(g_content_length, "CONTENT_LENGTH");
  SET_GLOBAL(g_http_connection, "CONNECTION");
  id_set_backtrace = rb_intern("set_backtrace");
  init_pitchfork_httpdate();

  id_is_chunked_p = rb_intern("is_chunked?");

  init_epollexclusive(mPitchfork);
  init_child_subreaper(mPitchfork);
  init_pitchfork_memory_page(mPitchfork);
}
#undef SET_GLOBAL
