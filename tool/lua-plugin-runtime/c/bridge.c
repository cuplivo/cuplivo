/*
 * bridge.c -- variant D host ABI for a Lua 5.4 plugin runtime compiled to wasm.
 *
 * Exports (the entire ABI the Dart host needs):
 *   memory
 *   _initialize()                              reactor ctor (wasi-libc)
 *   cuplivo_alloc(len) -> ptr                  host allocates request buffers
 *   cuplivo_free(ptr)
 *   cuplivo_dispatch(req_ptr, req_len) -> ptr  JSON in, JSON out (NUL-terminated)
 *   cuplivo_resp_len() -> i32                  length of the last response
 *   cuplivo_version() -> ptr                   sanity string
 *
 * Imports (the only host function the guest may call):
 *   cuplivo.host_call(req_ptr, req_len, resp_ptr, resp_cap) -> i32
 *     >=0 : number of bytes written to resp_ptr (JSON)
 *     <0  : host-side failure; guest raises a Lua error
 *
 * Deliberately NOT opened: io, os, package, debug. Their sources are not even
 * compiled in, so the module cannot touch the filesystem or the process.
 */
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#include "lua.h"
#include "lauxlib.h"
#include "lualib.h"

#include "bootstrap_lua.h" /* generated: bootstrap_lua[], bootstrap_lua_len */

__attribute__((import_module("cuplivo"), import_name("host_call")))
extern int32_t cuplivo_host_call(const char *req, int32_t req_len,
                                 char *resp, int32_t resp_cap);

/* ---- response buffer (survives until the next dispatch) ------------------ */
static char  *g_resp     = NULL;
static int32_t g_resp_len = 0;
static size_t g_resp_cap  = 0;

static int resp_reserve(size_t need) {
  if (need <= g_resp_cap) return 1;
  size_t cap = g_resp_cap ? g_resp_cap : 4096;
  while (cap < need) cap *= 2;
  char *p = (char *)realloc(g_resp, cap);
  if (!p) return 0;
  g_resp = p;
  g_resp_cap = cap;
  return 1;
}

static void resp_set(const char *s, size_t n) {
  if (!resp_reserve(n + 1)) { g_resp_len = 0; return; }
  memcpy(g_resp, s, n);
  g_resp[n] = '\0';
  g_resp_len = (int32_t)n;
}

static const char kErrPrefix[] = "{\"ok\":false,\"error\":\"";
static const char kHex[] = "0123456789abcdef";

static void resp_error(const char *msg) {
  /* minimal JSON string escaping; no stdio, so the module imports no fd_* */
  size_t n = strlen(msg), i, o = 0;
  const size_t plen = sizeof kErrPrefix - 1;
  if (!resp_reserve(n * 6 + 32)) { g_resp_len = 0; return; }
  memcpy(g_resp, kErrPrefix, plen);
  o += plen;
  for (i = 0; i < n; i++) {
    unsigned char c = (unsigned char)msg[i];
    if (c == '"' || c == '\\') { g_resp[o++] = '\\'; g_resp[o++] = (char)c; }
    else if (c == '\n') { g_resp[o++] = '\\'; g_resp[o++] = 'n'; }
    else if (c == '\r') { g_resp[o++] = '\\'; g_resp[o++] = 'r'; }
    else if (c == '\t') { g_resp[o++] = '\\'; g_resp[o++] = 't'; }
    else if (c < 0x20)  {
      g_resp[o++] = '\\'; g_resp[o++] = 'u'; g_resp[o++] = '0'; g_resp[o++] = '0';
      g_resp[o++] = kHex[(c >> 4) & 0xF]; g_resp[o++] = kHex[c & 0xF];
    }
    else g_resp[o++] = (char)c;
  }
  g_resp[o++] = '"'; g_resp[o++] = '}';
  g_resp[o] = '\0';
  g_resp_len = (int32_t)o;
}

/* ---- host_call bridge exposed to Lua as cuplivo.host_call ---------------- */
static char g_host_resp[65536];

static int l_host_call(lua_State *L) {
  size_t n = 0;
  const char *req = luaL_checklstring(L, 1, &n);
  int32_t r = cuplivo_host_call(req, (int32_t)n, g_host_resp, (int32_t)sizeof g_host_resp);
  if (r < 0) return luaL_error(L, "host_call rejected the request (code %d)", (int)r);
  if ((size_t)r > sizeof g_host_resp) return luaL_error(L, "host_call overran the response buffer");
  lua_pushlstring(L, g_host_resp, (size_t)r);
  return 1;
}

/* ---- library set: no io, no os, no package, no debug --------------------- */
static void open_selected(lua_State *L) {
  static const luaL_Reg libs[] = {
    {LUA_GNAME,        luaopen_base},
    {LUA_STRLIBNAME,   luaopen_string},
    {LUA_TABLIBNAME,   luaopen_table},
    {LUA_MATHLIBNAME,  luaopen_math},
    {LUA_UTF8LIBNAME,  luaopen_utf8},
    {LUA_COLIBNAME,    luaopen_coroutine},
    {NULL, NULL}
  };
  const luaL_Reg *l;
  for (l = libs; l->func != NULL; l++) {
    luaL_requiref(L, l->name, l->func, 1);
    lua_pop(L, 1);
  }
}

static lua_State *new_state(void) {
  lua_State *L = luaL_newstate();
  if (!L) return NULL;
  open_selected(L);
  lua_pushcfunction(L, l_host_call);
  lua_setglobal(L, "__cuplivo_host_call");
  if (luaL_loadbuffer(L, (const char *)bootstrap_lua, bootstrap_lua_len, "=bootstrap") != LUA_OK) {
    return L; /* bootstrap failure surfaces on the first dispatch */
  }
  if (lua_pcall(L, 0, 0, 0) != LUA_OK) return L;
  return L;
}

/* ---- abort: trap, and keep stdio out of the module ----------------------- */
/* ldo.c references abort() (Lua's unprotected error path). wasi-libc's abort
 * reaches __stdio_exit -> __stdio_write/__stdio_seek -> fd_write/fd_seek, which
 * is the entire reason a Lua module normally needs 8 WASI imports. A wasm trap
 * is both the correct sandbox semantics and a far smaller import surface. */
__attribute__((noreturn)) void abort(void) { __builtin_trap(); }

/* ---- exported ABI -------------------------------------------------------- */

/* Built with -nostartfiles, so wasi-libc's crt1-reactor is absent. That is the
 * point: crt1-reactor's preopen scan is what drags the fd_prestat and fd_close
 * family into the import list. We still need a ctor entry point for malloc, so
 * provide the reactor's contract ourselves. */
extern void __wasm_call_ctors(void) __attribute__((weak));

__attribute__((export_name("_initialize")))
void cuplivo_initialize(void) {
  if (__wasm_call_ctors) __wasm_call_ctors();
}

__attribute__((export_name("cuplivo_alloc")))
void *cuplivo_alloc(int32_t len) { return malloc((size_t)(len > 0 ? len : 1)); }

__attribute__((export_name("cuplivo_free")))
void cuplivo_free(void *p) { free(p); }

__attribute__((export_name("cuplivo_resp_len")))
int32_t cuplivo_resp_len(void) { return g_resp_len; }

static const char kVersion[] = "cuplivo-lua-wasm/1 (Lua 5.4.7, selected libs)";

__attribute__((export_name("cuplivo_version")))
const char *cuplivo_version(void) { return kVersion; }

/* Round R2d variant 乙 probe: one state survives between dispatches. */
static lua_State *g_L = NULL;

__attribute__((export_name("cuplivo_reset")))
void cuplivo_reset(void) {
  if (g_L != NULL) { lua_close(g_L); g_L = NULL; }
}

__attribute__((export_name("cuplivo_dispatch")))
const char *cuplivo_dispatch(const char *req, int32_t req_len) {
  lua_State *L = g_L;
  if (req == NULL || req_len <= 0) { resp_error("empty request"); return g_resp; }
  if (L == NULL) {
    L = new_state();
    if (L == NULL) { resp_error("luaL_newstate failed (out of memory)"); return g_resp; }
    g_L = L;
  }
  lua_settop(L, 0);

  lua_getglobal(L, "__cuplivo_dispatch");
  if (!lua_isfunction(L, -1)) {
    resp_error("bootstrap did not define __cuplivo_dispatch");
    cuplivo_reset();
    return g_resp;
  }
  lua_pushlstring(L, req, (size_t)req_len);
  if (lua_pcall(L, 1, 1, 0) != LUA_OK) {
    const char *err = lua_tostring(L, -1);
    resp_error(err ? err : "lua error (non-string)");
    /* A state that raised is discarded; the next dispatch rebuilds it. */
    cuplivo_reset();
    return g_resp;
  }
  if (!lua_isstring(L, -1)) {
    resp_error("dispatch returned a non-string");
    cuplivo_reset();
    return g_resp;
  }
  {
    size_t n = 0;
    const char *s = lua_tolstring(L, -1, &n);
    resp_set(s, n);
  }
  lua_settop(L, 0);
  return g_resp;
}
