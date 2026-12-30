// Standalone native Windows Point-to-Ask unit tests (mirroring tests/point_mac_test.m).
// Build: clang++ --target=x86_64-pc-windows-msvc -Wall -Wextra -Werror tests/point_win_test.cpp
//   user32.lib gdi32.lib advapi32.lib dwmapi.lib wtsapi32.lib ole32.lib oleaut32.lib shell32.lib
//   shlwapi.lib version.lib windowscodecs.lib uiautomationcore.lib d3d11.lib dxgi.lib
//   runtimeobject.lib uuid.lib -o point_win_test.exe
#include "../native/point_win.cpp"
#include <assert.h>

static void test_window_picking_and_overlay_filter(void) {
  PtWinLayer layers[3] = {
      {{0, 0, 1920, 1080}, 1.0, 1},   // own overlay skipped
      {{100, 100, 400, 300}, 0.0, 0}, // transparent skipped
      {{80, 80, 500, 400}, 1.0, 0},   // real target hit
  };
  assert(pt_pick_top_window(layers, 3, PtPoint{200, 200}) == 2);
  assert(pt_pick_top_window(layers, 3, PtPoint{10, 10}) == -1);

  assert(pt_is_self_overlay_style(WS_POPUP, WS_EX_TOPMOST | WS_EX_TOOLWINDOW) == 1);
  assert(pt_is_self_overlay_style(WS_POPUP, WS_EX_NOACTIVATE) == 1);
  assert(pt_is_self_overlay_style(WS_POPUP, WS_EX_TRANSPARENT) == 1);
  assert(pt_is_self_overlay_style(WS_POPUP, 0) == 1);
  assert(pt_is_self_overlay_style(WS_OVERLAPPEDWINDOW, 0) == 0);
}

static void test_bundle_id_and_password_guards(void) {
  char bid[132];
  assert(pt_make_win_bundle_id("C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe", bid, sizeof(bid)));
  assert(strcmp(bid, "win.chrome") == 0);
  assert(pt_make_win_bundle_id("Code - Insiders.exe", bid, sizeof(bid)));
  assert(strcmp(bid, "win.code-insiders") == 0);
  assert(pt_make_win_bundle_id("", bid, sizeof(bid)));
  assert(strcmp(bid, "win.unknown") == 0);
  assert(pt_valid_bundle_id("win.chrome"));
  assert(!pt_valid_bundle_id(""));
  assert(!pt_valid_bundle_id("../bad"));
  assert(!pt_valid_bundle_id("win/bad"));

  assert(pt_is_password_manager_id("win.1password"));
  assert(pt_is_password_manager_id("Bitwarden.exe"));
  assert(pt_is_password_manager_id("KeePassXC.exe"));
  assert(pt_is_password_manager_id("CredentialUIBroker.exe"));
  assert(pt_is_password_manager_id("LockApp.exe"));
  assert(!pt_is_password_manager_id("win.chrome"));
  assert(!pt_is_password_manager_id("win.code"));

  assert(pt_is_password_class("PasswordBox"));
  assert(pt_is_password_class("Windows.UI.Xaml.Controls.PasswordBox"));
  assert(!pt_is_password_class("TextBox"));
  assert(pt_is_password_window_class(L"Credential Dialog Xaml Host"));
  assert(!pt_is_password_window_class(L"Chrome_WidgetWin_1"));

  // Long (>260 char) path must extract basename BEFORE UTF-8 length capping so password managers are still caught.
  wchar_t long_path[340];
  wcscpy_s(long_path, 340, L"C:\\");
  for (int i = 0; i < 26; ++i) wcsncat_s(long_path, 340, L"nested_dir\\", _TRUNCATE);
  wcsncat_s(long_path, 340, L"1Password.exe", _TRUNCATE);
  const wchar_t *base_w = pt_wide_basename(long_path);
  char *base_u = pt_wide_to_utf8_cap(base_w, -1, 256);
  assert(base_u && strcmp(base_u, "1Password.exe") == 0);
  assert(pt_make_win_bundle_id(base_u, bid, sizeof(bid)));
  assert(strcmp(bid, "win.1password") == 0);
  assert(pt_is_password_manager_id(bid) && pt_is_password_manager_id(base_u));
  free(base_u);

  // 3-state UIA safety classification: missing properties must fail closed as UNKNOWN, never SAFE.
  assert(pt_classify_uia_safety(1, 0, 1, "TextBox") == PT_SAFETY_SAFE);
  assert(pt_classify_uia_safety(1, 1, 1, "TextBox") == PT_SAFETY_PROTECTED);
  assert(pt_classify_uia_safety(1, 0, 1, "PasswordBox") == PT_SAFETY_PROTECTED);
  assert(pt_classify_uia_safety(0, 0, 1, "TextBox") == PT_SAFETY_UNKNOWN);
  assert(pt_classify_uia_safety(1, 0, 0, NULL) == PT_SAFETY_UNKNOWN);
  assert(pt_classify_uia_safety(0, 0, 1, "PasswordBox") == PT_SAFETY_PROTECTED);

  // Focus window binding: same-PID two windows must not cross-match; overlay-only foreground restore.
  HWND w1 = (HWND)(uintptr_t)0x1001;
  HWND w2 = (HWND)(uintptr_t)0x2002;
  assert(pt_focus_belongs_to_window(w1, w1, 42, 42, 42) == 1);
  assert(pt_focus_belongs_to_window(w2, w1, 42, 42, 42) == 0);
  assert(pt_focus_belongs_to_window(w1, w1, 99, 42, 43) == 0);
  assert(pt_should_restore_fg(1, w2, w1, 1, 42, 42, 1) == 1);
  assert(pt_should_restore_fg(0, w2, w1, 1, 42, 42, 1) == 0);
  assert(pt_should_restore_fg(1, w1, w1, 1, 42, 42, 1) == 0);
  assert(pt_should_restore_fg(1, w2, w1, 1, 42, 42, 0) == 0);

  // Session revocation events, WTS readiness gate, refcounted timeout cleanup, and listener loss revocation.
  assert(pt_wts_event_revokes(WTS_SESSION_LOCK) == 1);
  assert(pt_wts_event_revokes(WTS_SESSION_UNLOCK) == 1);
  assert(pt_wts_event_revokes(WTS_CONSOLE_DISCONNECT) == 1);
  assert(pt_wts_event_revokes(WTS_REMOTE_DISCONNECT) == 1);
  assert(pt_wts_event_revokes(0x5 /* WTS_SESSION_LOGON */) == 0);
  assert(pt_eval_session_begin(1, 0) == 0);
  assert(pt_eval_session_begin(0, 0) == 1);
  assert(pt_eval_session_begin(1, 1) == 1);
  assert(pt_eval_revoked_state(0, 1, 0) == 0);
  assert(pt_eval_revoked_state(0, 0, 0) == 1); // WTS listener died mid-session -> revoked!
  assert(pt_eval_revoked_state(1, 1, 0) == 1);
  assert(pt_eval_revoked_state(-1, 0, 0) == 0);
  assert(pt_eval_revoked_state(-1, 0, 1) == 1);
  assert(pt_pid_matches_bound(1, 42, 42, 10) == 1);
  assert(pt_pid_matches_bound(1, 10, 42, 10) == 1);
  assert(pt_pid_matches_bound(1, 99, 42, 10) == 0);
  assert(pt_pid_matches_bound(0, 42, 42, 10) == 0);
  // Simulated timeout + late thread exit releases PtWtsInit cleanly on the second decrement.
  PtWtsInit *winit = pt_wts_init_create();
  assert(winit != NULL);
  InterlockedExchange(&winit->cancel, 1);
  assert(pt_wts_init_release(winit) == 0); // caller timed out and released its ref
  assert(pt_wts_init_release(winit) == 1); // late worker thread released final ref -> freed cleanly

  assert(pt_is_secure_desktop_name(L"Winlogon"));
  assert(pt_is_secure_desktop_name(L"Screen-saver"));
  assert(pt_is_secure_desktop_name(L""));
  assert(!pt_is_secure_desktop_name(L"Default"));
}

// ---- Deterministic Mock UIA tests exercising exact production PtUiaOps paths ----

struct MockUiaNode {
  CONTROLTYPEID ct;
  PtRect rect;
  int has_rect;
  PtSafety safety;
  int pid_ok;
  DWORD pid;
  int nwh_ok;
  HWND nwh;
  HWND root_hwnd;
  const char *name;
  const char *selection;
  MockUiaNode *parent;
  int parent_err;
  MockUiaNode **children;
  int child_count;
  int list_err;
  int null_child_at; // >= 0 injects a NULL child element error at that index
  ULONGLONG list_cost_ms = 0;
};

struct MockUiaCtx {
  HWND desktop;
  ULONGLONG now;
  int active_gen;
  int screen_locked;
  int live_refs;
  struct {
    HWND hwnd;
    MockUiaNode *node;
    int fail;
    ULONGLONG cost_ms;
  } hwnd_map[8];
  int hwnd_count;
  int element_from_hwnd_calls;
};

static void mock_retain(void *c, void *) { ((MockUiaCtx *)c)->live_refs++; }
static void mock_release(void *c, void *) { ((MockUiaCtx *)c)->live_refs--; }

static int mock_element_from_hwnd(void *c, HWND h, void **out_el) {
  *out_el = NULL;
  MockUiaCtx *ctx = (MockUiaCtx *)c;
  ctx->element_from_hwnd_calls++;
  for (int i = 0; i < ctx->hwnd_count; ++i) {
    if (ctx->hwnd_map[i].hwnd == h) {
      ctx->now += ctx->hwnd_map[i].cost_ms;
      if (ctx->hwnd_map[i].fail || !ctx->hwnd_map[i].node) return 0;
      mock_retain(c, ctx->hwnd_map[i].node);
      *out_el = ctx->hwnd_map[i].node;
      return 1;
    }
  }
  return 0;
}

static int mock_is_screen_locked(void *c) { return ((MockUiaCtx *)c)->screen_locked; }

static int mock_read_meta(void *, void *node, double, PtUiaNodeMeta *out) {
  memset(out, 0, sizeof(*out));
  MockUiaNode *m = (MockUiaNode *)node;
  if (!m) return 0;
  out->ok = 1;
  out->ct = m->ct;
  out->dip_rect = m->rect;
  out->has_rect = m->has_rect;
  out->safety = m->safety;
  out->pid_ok = m->pid_ok;
  out->pid = m->pid;
  out->nwh_ok = m->nwh_ok;
  out->nwh = m->nwh;
  out->name = (m->safety == PT_SAFETY_SAFE && m->name) ? _strdup(m->name) : NULL;
  return 1;
}

static int mock_list_children(void *c, void *node, int max_kids, void ***out_kids, int *out_count, int *out_truncated) {
  *out_kids = NULL;
  *out_count = 0;
  *out_truncated = 0;
  MockUiaCtx *ctx = (MockUiaCtx *)c;
  MockUiaNode *m = (MockUiaNode *)node;
  if (!m) return 0;
  if (m->list_cost_ms > 0) ctx->now += m->list_cost_ms;
  if (m->list_err) return 0;
  int n = m->child_count;
  if (n <= 0) return 1;
  if (n > max_kids) {
    n = max_kids;
    *out_truncated = 1;
  }
  void **arr = (void **)calloc((size_t)n, sizeof(void *));
  if (!arr) return 0;
  for (int i = 0; i < n; ++i) {
    if (m->null_child_at >= 0 && i == m->null_child_at) {
      for (int j = 0; j < i; ++j) mock_release(c, arr[j]);
      free(arr);
      return 0; // mirrors COM GetElement failure/NULL returning 0
    }
    arr[i] = m->children[i];
    mock_retain(c, arr[i]);
  }
  *out_kids = arr;
  *out_count = n;
  return 1;
}

static int mock_get_parent(void *c, void *node, void **out_parent) {
  *out_parent = NULL;
  MockUiaNode *m = (MockUiaNode *)node;
  if (!m || m->parent_err) return 0;
  if (m->parent) {
    mock_retain(c, m->parent);
    *out_parent = m->parent;
  }
  return 1;
}

static HWND mock_root_of_hwnd(void *, HWND h) {
  if (h == (HWND)(uintptr_t)0xA001 || h == (HWND)(uintptr_t)0xA002 || h == (HWND)(uintptr_t)0xA003) {
    return (HWND)(uintptr_t)0xA001;
  }
  if (h == (HWND)(uintptr_t)0xB001 || h == (HWND)(uintptr_t)0xB002) {
    return (HWND)(uintptr_t)0xB001;
  }
  return h;
}

static HWND mock_desktop_hwnd(void *c) { return ((MockUiaCtx *)c)->desktop; }

static char *mock_read_selection(void *, void *node, size_t, int, ULONGLONG) {
  MockUiaNode *m = (MockUiaNode *)node;
  return (m && m->selection && *m->selection) ? _strdup(m->selection) : NULL;
}

static ULONGLONG mock_now_ms(void *c) { return ((MockUiaCtx *)c)->now; }
static int mock_is_current(void *c, int gen) { return ((MockUiaCtx *)c)->active_gen == gen; }

static void test_mock_uia_safety_focus_and_truncation(void) {
  HWND topA = (HWND)(uintptr_t)0xA001;
  HWND childA = (HWND)(uintptr_t)0xA002;
  HWND topB = (HWND)(uintptr_t)0xB001;
  HWND childB = (HWND)(uintptr_t)0xB002;
  MockUiaCtx ctx;
  memset(&ctx, 0, sizeof(ctx));
  ctx.desktop = (HWND)(uintptr_t)0xD000;
  ctx.now = 1000;
  ctx.active_gen = 7;
  PtUiaOps ops = {
      &ctx, mock_retain, mock_release, mock_element_from_hwnd, mock_read_meta, mock_list_children,
      mock_get_parent, mock_root_of_hwnd, mock_desktop_hwnd, mock_read_selection,
      mock_now_ms, mock_is_current, mock_is_screen_locked,
  };

  // 1. Broken ancestor chain: child HWND maps GA_ROOT==topA, but UIA parent chain ends at NULL before visiting topA.
  MockUiaNode broken_child = {UIA_PaneControlTypeId, {10, 10, 200, 200}, 1, PT_SAFETY_SAFE, 1, 100, 1, childA, topA, "pane", NULL, NULL, 0, NULL, 0, 0, -1};
  assert(pt_uia_ancestors_safe_ops(&ops, &broken_child, topA, 100, 100, 7, 2000) == PT_SAFETY_UNKNOWN);

  // Valid ancestor chain reaching topA -> PT_SAFETY_SAFE.
  MockUiaNode winA = {UIA_WindowControlTypeId, {0, 0, 800, 600}, 1, PT_SAFETY_SAFE, 1, 100, 1, topA, topA, "WinA", NULL, NULL, 0, NULL, 0, 0, -1};
  broken_child.parent = &winA;
  assert(pt_uia_ancestors_safe_ops(&ops, &broken_child, topA, 100, 100, 7, 2000) == PT_SAFETY_SAFE);

  // 2. Child GetElement failure AFTER a parent candidate was recorded must fail closed (-1), never return parent candidate.
  MockUiaNode leaf_ok = {UIA_TextControlTypeId, {20, 20, 100, 20}, 1, PT_SAFETY_SAFE, 1, 100, 0, NULL, topA, "ok", NULL, &broken_child, 0, NULL, 0, 0, -1};
  MockUiaNode *kids_with_err[2] = {&leaf_ok, &leaf_ok};
  MockUiaNode parent_cand = {UIA_GroupControlTypeId, {10, 10, 200, 100}, 1, PT_SAFETY_SAFE, 1, 100, 0, NULL, topA, "grp", NULL, &winA, 0, kids_with_err, 2, 0, 1};
  MockUiaNode *win_kids[1] = {&parent_cand};
  winA.children = win_kids;
  winA.child_count = 1;
  PtHitResult hit;
  assert(pt_uia_hit_root_ops(&ops, &winA, 0, topA, 100, 100, PtPoint{50, 30}, 1.0, 7, 0, 2000, 16, &hit) == -1);
  assert(hit.depth == 0);
  pt_hit_result_free(&ops, &hit);

  // 3. Cross-process node embedded inside winA (PID 999 != real_pid 100 and != host_pid 100) must fail closed (-1).
  parent_cand.null_child_at = -1;
  MockUiaNode foreign_leaf = {UIA_TextControlTypeId, {20, 20, 100, 20}, 1, PT_SAFETY_SAFE, 1, 999, 0, NULL, topA, "secret", NULL, &parent_cand, 0, NULL, 0, 0, -1};
  MockUiaNode *foreign_kids[1] = {&foreign_leaf};
  parent_cand.children = foreign_kids;
  parent_cand.child_count = 1;
  assert(pt_uia_hit_root_ops(&ops, &winA, 0, topA, 100, 100, PtPoint{50, 30}, 1.0, 7, 0, 2000, 16, &hit) == -1);
  pt_hit_result_free(&ops, &hit);

  // 4. Truncation symmetry across max_direct_children boundary (4 children, cap=4 ok vs cap=3 fails closed on BOTH hover & pick).
  MockUiaNode sibs[4];
  MockUiaNode *sib_ptrs[4];
  for (int i = 0; i < 4; ++i) {
    sibs[i] = MockUiaNode{UIA_TextControlTypeId, {20.0 + i * 30.0, 20, 25, 20}, 1, PT_SAFETY_SAFE, 1, 100, 0, NULL, topA, "item", NULL, &parent_cand, 0, NULL, 0, 0, -1};
    sib_ptrs[i] = &sibs[i];
  }
  parent_cand.children = sib_ptrs;
  parent_cand.child_count = 4;
  // Within cap=4: BOTH hover and pick succeed (1).
  assert(pt_uia_hit_root_ops(&ops, &winA, 0, topA, 100, 100, PtPoint{25, 25}, 1.0, 7, 0, 2000, 4, &hit) == 1);
  pt_hit_result_free(&ops, &hit);
  assert(pt_uia_hit_root_ops(&ops, &winA, 0, topA, 100, 100, PtPoint{25, 25}, 1.0, 7, 1, 2000, 4, &hit) == 1);
  pt_hit_result_free(&ops, &hit);
  // Exceeding cap=3: BOTH hover (is_pick=0) AND pick (is_pick=1) fail closed symmetrically (-1).
  assert(pt_uia_hit_root_ops(&ops, &winA, 0, topA, 100, 100, PtPoint{25, 25}, 1.0, 7, 0, 2000, 3, &hit) == -1);
  pt_hit_result_free(&ops, &hit);
  assert(pt_uia_hit_root_ops(&ops, &winA, 0, topA, 100, 100, PtPoint{25, 25}, 1.0, 7, 1, 2000, 3, &hit) == -1);
  pt_hit_result_free(&ops, &hit);

  // 5. Focus selection: shared host HWND containing Edit A (stale selection) + Edit B (focused, empty selection)
  //    must NEVER return Edit A's selection; and same-PID Window B live focus must NOT leak into Window A or false-abort.
  MockUiaNode editA = {UIA_EditControlTypeId, {10, 10, 100, 30}, 1, PT_SAFETY_SAFE, 1, 100, 0, NULL, topA, "A", "stale secret from A", &broken_child, 0, NULL, 0, 0, -1};
  MockUiaNode editB = {UIA_EditControlTypeId, {10, 50, 100, 30}, 1, PT_SAFETY_SAFE, 1, 100, 0, NULL, topA, "B", "", &broken_child, 0, NULL, 0, 0, -1};
  MockUiaNode *two_edits[2] = {&editA, &editB};
  broken_child.children = two_edits;
  broken_child.child_count = 2;
  int prot = 0;
  // Overlay took focus so live_focus is NULL; saved_focus is shared host `broken_child` (no direct selection).
  // Must return NULL (omitting selection rather than stealing editA's stale text).
  char *sel_shared = pt_pick_focus_selection_ops(&ops, NULL, &broken_child, topA, 100, 100, 7, 2000, &prot);
  assert(sel_shared == NULL && prot == 0);
  // Direct live focus on editB (empty selection) returns NULL without scanning editA.
  char *sel_b = pt_pick_focus_selection_ops(&ops, &editB, NULL, topA, 100, 100, 7, 2000, &prot);
  assert(sel_b == NULL && prot == 0);
  // Direct saved focus on an edit HWND with selection returns its exact selection.
  editA.nwh_ok = 1;
  editA.nwh = childA;
  char *sel_a = pt_pick_focus_selection_ops(&ops, NULL, &editA, topA, 100, 100, 7, 2000, &prot);
  assert(sel_a != NULL && strcmp(sel_a, "stale secret from A") == 0 && prot == 0);
  free(sel_a);
  // Same-PID Window B has live focus with selection; picking Window A must NOT read Window B's text and must NOT false-abort.
  MockUiaNode winB = {UIA_WindowControlTypeId, {0, 0, 800, 600}, 1, PT_SAFETY_SAFE, 1, 100, 1, topB, topB, "WinB", NULL, NULL, 0, NULL, 0, 0, -1};
  MockUiaNode editWinB = {UIA_EditControlTypeId, {10, 10, 100, 30}, 1, PT_SAFETY_SAFE, 1, 100, 1, childB, topB, "EditB", "winB text", &winB, 0, NULL, 0, 0, -1};
  char *sel_cross = pt_pick_focus_selection_ops(&ops, &editWinB, NULL, topA, 100, 100, 7, 2000, &prot);
  assert(sel_cross == NULL && prot == 0);
  // Password ancestor on saved focus must abort (prot == 1).
  MockUiaNode pw_box = {UIA_EditControlTypeId, {10, 10, 100, 30}, 1, PT_SAFETY_PROTECTED, 1, 100, 1, childA, topA, "pw", "hunter2", &winA, 0, NULL, 0, 0, -1};
  char *sel_pw = pt_pick_focus_selection_ops(&ops, NULL, &pw_box, topA, 100, 100, 7, 2000, &prot);
  assert(sel_pw == NULL && prot == 1);

  // 6. Astra PR 1 P2-1 regression: UIA root-acquire timeout returns PT_HIT_TIMEOUT (-2) instead of
  //    PT_HIT_WINDOW_ONLY (0); subsequent probe within deadline finds local target; confirmed empty
  //    self-drawn window returns PT_HIT_WINDOW_ONLY (0); unreadable root fails closed (PT_HIT_FAIL).
  MockUiaNode emptyWin = {UIA_WindowControlTypeId, {0, 0, 800, 600}, 1, PT_SAFETY_SAFE, 1, 100, 1, topA, topA, "Canvas", NULL, NULL, 0, NULL, 0, 0, -1};
  MockUiaNode localBtn = {UIA_ButtonControlTypeId, {40, 40, 120, 32}, 1, PT_SAFETY_SAFE, 1, 100, 0, NULL, topA, "Run", NULL, &winA, 0, NULL, 0, 0, -1};
  MockUiaNode *local_kids[1] = {&localBtn};
  winA.children = local_kids;
  winA.child_count = 1;
  ctx.hwnd_count = 1;
  ctx.hwnd_map[0] = {topA, &winA, 0, 80}; // first hover costs 80ms > 70ms deadline -> timeout!
  ctx.now = 1000;
  assert(pt_uia_hit_window_ops(&ops, topA, topA, 100, 100, PtPoint{60, 50}, 1.0, 7, 0, 1070, 16, &hit) == PT_HIT_TIMEOUT);
  assert(hit.timed_out == 1 && hit.depth == 0);
  pt_hit_result_free(&ops, &hit);
  // Next hover within deadline hits local button cleanly.
  ctx.hwnd_map[0].cost_ms = 5;
  ctx.now = 2000;
  assert(pt_uia_hit_window_ops(&ops, topA, topA, 100, 100, PtPoint{60, 50}, 1.0, 7, 0, 2070, 16, &hit) == PT_HIT_LOCAL);
  assert(hit.depth == 2);
  pt_hit_result_free(&ops, &hit);
  // Confirmed empty self-drawn window returns PT_HIT_WINDOW_ONLY (0).
  ctx.hwnd_map[0] = {topA, &emptyWin, 0, 2};
  ctx.now = 3000;
  assert(pt_uia_hit_window_ops(&ops, topA, topA, 100, 100, PtPoint{60, 50}, 1.0, 7, 0, 3070, 16, &hit) == PT_HIT_WINDOW_ONLY);
  pt_hit_result_free(&ops, &hit);
  // Empty list_children call that exhausts hover (70ms) OR pick (180ms) deadline MUST return PT_HIT_TIMEOUT,
  // never PT_HIT_WINDOW_ONLY (closes Round 1 P2-1).
  emptyWin.list_cost_ms = 80;
  ctx.now = 3200;
  assert(pt_uia_hit_window_ops(&ops, topA, topA, 100, 100, PtPoint{60, 50}, 1.0, 7, 0, 3270, 16, &hit) == PT_HIT_TIMEOUT);
  assert(hit.timed_out == 1 && hit.depth == 0);
  pt_hit_result_free(&ops, &hit);
  emptyWin.list_cost_ms = 200;
  ctx.now = 3500;
  assert(pt_uia_hit_window_ops(&ops, topA, topA, 100, 100, PtPoint{60, 50}, 1.0, 7, 1, 3680, 16, &hit) == PT_HIT_TIMEOUT);
  assert(hit.timed_out == 1 && hit.depth == 0);
  pt_hit_result_free(&ops, &hit);
  emptyWin.list_cost_ms = 0;
  // Root acquire failure without timeout fails closed (PT_HIT_FAIL).
  ctx.hwnd_map[0] = {topA, NULL, 1, 2};
  ctx.now = 4000;
  assert(pt_uia_hit_window_ops(&ops, topA, topA, 100, 100, PtPoint{60, 50}, 1.0, 7, 0, 4070, 16, &hit) == PT_HIT_FAIL);
  pt_hit_result_free(&ops, &hit);

  // 7. Subtree & window-region safety verifier (PR 2): pruning disjoint password box, rejecting
  //    overlapping password box, foreign PID, truncation, multi-child required_hwnds coverage,
  //    timeout on empty list_children, post-capture content mutation, and screen lock abort.
  HWND childA2 = (HWND)(uintptr_t)0xA003;
  MockUiaNode safeBtn = {UIA_ButtonControlTypeId, {20, 20, 100, 40}, 1, PT_SAFETY_SAFE, 1, 100, 0, NULL, topA, "OK", NULL, &winA, 0, NULL, 0, 0, -1, 0};
  MockUiaNode farPw = {UIA_EditControlTypeId, {500, 400, 150, 30}, 1, PT_SAFETY_PROTECTED, 1, 100, 0, NULL, topA, "Secret", NULL, &winA, 0, NULL, 0, 0, -1, 0};
  MockUiaNode *win_mixed[2] = {&safeBtn, &farPw};
  winA.children = win_mixed;
  winA.child_count = 2;
  ctx.hwnd_count = 1;
  ctx.hwnd_map[0] = {topA, &winA, 0, 1};
  ctx.now = 5000;
  int rprot = 0;
  const char *rreason = NULL;
  // Disjoint password box at (500,400) pruned when clipping (10,10,200,150) -> safe!
  assert(pt_verify_safe_window_region_ops(&ops, topA, NULL, 0, 100, 100, PtRect{10, 10, 200, 150}, 1.0, 7, 6000, 4096, 16, &rprot, &rreason) == 1);
  // Clip overlapping (500,400) hits farPw -> rejected as ax_protected with prot=1!
  assert(pt_verify_safe_window_region_ops(&ops, topA, NULL, 0, 100, 100, PtRect{480, 380, 200, 100}, 1.0, 7, 6000, 4096, 16, &rprot, &rreason) == 0);
  assert(rprot == 1 && rreason && strcmp(rreason, "ax_protected") == 0);
  // Foreign PID node overlapping clip -> rejected!
  MockUiaNode foreignNode = {UIA_TextControlTypeId, {30, 30, 60, 20}, 1, PT_SAFETY_SAFE, 1, 777, 0, NULL, topA, "Other", NULL, &winA, 0, NULL, 0, 0, -1, 0};
  MockUiaNode *win_foreign[1] = {&foreignNode};
  winA.children = win_foreign;
  winA.child_count = 1;
  assert(pt_verify_safe_window_region_ops(&ops, topA, NULL, 0, 100, 100, PtRect{10, 10, 200, 150}, 1.0, 7, 6000, 4096, 16, &rprot, &rreason) == 0);
  assert(rprot == 1 && rreason && strcmp(rreason, "ax_protected") == 0);
  // Child truncation (max_direct_children=1 with 2 children) -> rejected as subtree_budget!
  winA.children = win_mixed;
  winA.child_count = 2;
  assert(pt_verify_safe_window_region_ops(&ops, topA, NULL, 0, 100, 100, PtRect{10, 10, 200, 150}, 1.0, 7, 6000, 4096, 1, &rprot, &rreason) == 0);
  assert(rreason && strcmp(rreason, "subtree_budget") == 0);
  // Empty list_children exhausting deadline inside region verifier -> fails closed with subtree_budget!
  emptyWin.list_cost_ms = 2000;
  ctx.hwnd_map[0] = {topA, &emptyWin, 0, 1};
  ctx.now = 5000;
  assert(pt_verify_safe_window_region_ops(&ops, topA, NULL, 0, 100, 100, PtRect{10, 10, 200, 150}, 1.0, 7, 6000, 4096, 16, &rprot, &rreason) == 0);
  assert(rreason && strcmp(rreason, "subtree_budget") == 0);
  emptyWin.list_cost_ms = 0;
  // Disconnected content_hwnd (not listed under topA's children) containing password box is caught!
  MockUiaNode childPw = {UIA_EditControlTypeId, {30, 30, 100, 25}, 1, PT_SAFETY_PROTECTED, 1, 200, 0, NULL, topA, "PW", NULL, NULL, 0, NULL, 0, 0, -1, 0};
  MockUiaNode *ch_kids[1] = {&childPw};
  MockUiaNode disconnChild = {UIA_PaneControlTypeId, {10, 10, 300, 200}, 1, PT_SAFETY_SAFE, 1, 200, 1, childA, topA, "UWP", NULL, &emptyWin, 0, ch_kids, 1, 0, -1, 0};
  childPw.parent = &disconnChild;
  ctx.hwnd_count = 2;
  ctx.hwnd_map[0] = {topA, &emptyWin, 0, 1};
  ctx.hwnd_map[1] = {childA, &disconnChild, 0, 1};
  ctx.now = 5000;
  HWND req1[1] = {childA};
  assert(pt_verify_safe_window_region_ops(&ops, topA, req1, 1, 200, 100, PtRect{20, 20, 150, 100}, 1.0, 7, 6000, 4096, 16, &rprot, &rreason) == 0);
  assert(rprot == 1 && rreason && strcmp(rreason, "ax_protected") == 0);
  // When childA IS already visited inside top_hwnd's subtree, element_from_hwnd is only called once.
  disconnChild.children = NULL;
  disconnChild.child_count = 0;
  MockUiaNode *top_with_child[1] = {&disconnChild};
  winA.children = top_with_child;
  winA.child_count = 1;
  ctx.hwnd_map[0] = {topA, &winA, 0, 1};
  ctx.element_from_hwnd_calls = 0;
  assert(pt_verify_safe_window_region_ops(&ops, topA, req1, 1, 200, 100, PtRect{20, 20, 150, 100}, 1.0, 7, 6000, 4096, 16, &rprot, &rreason) == 1);
  assert(ctx.element_from_hwnd_calls == 1);
  // Sibling intersecting child HWND (childA2) NOT in top_hwnd's UIA tree is independently verified and catches password!
  MockUiaNode sibPw = {UIA_EditControlTypeId, {40, 40, 80, 24}, 1, PT_SAFETY_PROTECTED, 1, 100, 0, NULL, topA, "Pin", NULL, NULL, 0, NULL, 0, 0, -1, 0};
  MockUiaNode *sib_kids[1] = {&sibPw};
  MockUiaNode disconnSib = {UIA_PaneControlTypeId, {15, 15, 200, 150}, 1, PT_SAFETY_SAFE, 1, 100, 1, childA2, topA, "SubPane", NULL, &winA, 0, sib_kids, 1, 0, -1, 0};
  sibPw.parent = &disconnSib;
  ctx.hwnd_count = 3;
  ctx.hwnd_map[2] = {childA2, &disconnSib, 0, 1};
  ctx.element_from_hwnd_calls = 0;
  HWND req2[2] = {childA, childA2};
  assert(pt_verify_safe_window_region_ops(&ops, topA, req2, 2, 200, 100, PtRect{20, 20, 150, 100}, 1.0, 7, 6000, 4096, 16, &rprot, &rreason) == 0);
  // topA visited childA inline, skipped childA refetch, fetched childA2 and caught sibPw -> 2 calls total.
  assert(ctx.element_from_hwnd_calls == 2 && rprot == 1 && rreason && strcmp(rreason, "ax_protected") == 0);
  // If a wrapper for content_hwnd under top_hwnd is pruned as disjoint, fallback element_from_hwnd(childA)
  // MUST still run and catch a password node inside content_hwnd!
  MockUiaNode disjointWrapper = {UIA_PaneControlTypeId, {600, 600, 50, 50}, 1, PT_SAFETY_SAFE, 1, 200, 1, childA, topA, "OffsetWrap", NULL, &winA, 0, NULL, 0, 0, -1, 0};
  MockUiaNode *top_with_disjoint[1] = {&disjointWrapper};
  winA.children = top_with_disjoint;
  winA.child_count = 1;
  disconnChild.children = ch_kids;
  disconnChild.child_count = 1;
  ctx.hwnd_count = 2;
  ctx.element_from_hwnd_calls = 0;
  assert(pt_verify_safe_window_region_ops(&ops, topA, req1, 1, 200, 100, PtRect{20, 20, 150, 100}, 1.0, 7, 6000, 4096, 16, &rprot, &rreason) == 0);
  assert(ctx.element_from_hwnd_calls == 2 && rprot == 1 && rreason && strcmp(rreason, "ax_protected") == 0);

  // 8. Post-capture UIA verification (Round 1 P1-1): catches password inserted after frame capture
  //    and rejects local click screenshot if clicked control moved/changed during capture.
  MockUiaNode *post_safe_kids[1] = {&safeBtn};
  winA.children = post_safe_kids;
  winA.child_count = 1;
  ctx.hwnd_count = 1;
  ctx.hwnd_map[0] = {topA, &winA, 0, 1};
  ctx.now = 5000;
  PtRect win_dip_r = {0, 0, 800, 600};
  PtRect btn_rect = {20, 20, 100, 40};
  assert(pt_verify_post_capture_uia_ops(&ops, topA, topA, NULL, 0, 100, 100, win_dip_r, btn_rect, 1.0,
                                        1, PtPoint{50, 35}, btn_rect, 7, 6000, 4096, 16, &rprot, &rreason) == 1);
  // Button moves during capture -> post-capture local click rejects with target_changed!
  safeBtn.rect = PtRect{220, 220, 100, 40};
  assert(pt_verify_post_capture_uia_ops(&ops, topA, topA, NULL, 0, 100, 100, win_dip_r, btn_rect, 1.0,
                                        1, PtPoint{50, 35}, btn_rect, 7, 6000, 4096, 16, &rprot, &rreason) == 0);
  assert(rreason && strcmp(rreason, "target_changed") == 0);
  safeBtn.rect = btn_rect;
  // Password control appears inside captured region during capture -> post-capture rejects as ax_protected!
  MockUiaNode latePw = {UIA_EditControlTypeId, {30, 30, 80, 20}, 1, PT_SAFETY_PROTECTED, 1, 100, 0, NULL, topA, "OTP", NULL, &winA, 0, NULL, 0, 0, -1, 0};
  MockUiaNode *post_pw_kids[2] = {&safeBtn, &latePw};
  winA.children = post_pw_kids;
  winA.child_count = 2;
  assert(pt_verify_post_capture_uia_ops(&ops, topA, topA, NULL, 0, 100, 100, win_dip_r, PtRect{10, 10, 200, 150}, 1.0,
                                        0, PtPoint{0, 0}, PtRect{10, 10, 200, 150}, 7, 6000, 4096, 16, &rprot, &rreason) == 0);
  assert(rprot == 1 && rreason && strcmp(rreason, "ax_protected") == 0);
  // Screen locked mid-check aborts with locked.
  winA.children = post_safe_kids;
  winA.child_count = 1;
  ctx.screen_locked = 1;
  assert(pt_verify_safe_window_region_ops(&ops, topA, NULL, 0, 100, 100, PtRect{20, 20, 150, 100}, 1.0, 7, 6000, 4096, 16, &rprot, &rreason) == 0);
  assert(rprot == 1 && rreason && strcmp(rreason, "locked") == 0);
  ctx.screen_locked = 0;

  assert(ctx.live_refs == 0);
}

static void test_climb_and_role_mapping(void) {
  assert(strcmp(pt_uia_role_name(UIA_TextControlTypeId, 16.0), "AXStaticText") == 0);
  assert(strcmp(pt_uia_role_name(UIA_EditControlTypeId, 24.0), "AXTextField") == 0);
  assert(strcmp(pt_uia_role_name(UIA_EditControlTypeId, 80.0), "AXTextArea") == 0);
  assert(strcmp(pt_uia_role_name(UIA_DocumentControlTypeId, 600.0), "AXWebArea") == 0);
  assert(strcmp(pt_uia_role_name(UIA_ListItemControlTypeId, 32.0), "AXListItem") == 0);

  PtRect winB = {0, 0, 1000, 800};
  PtPoint pt = {200, 150};
  PtClimbState st = {1, 0, {0, 0, 0, 0}};
  // Depth 0: short static text -> accepted and continues climbing.
  assert(pt_eval_climb_step(0, "AXStaticText", 1, PtRect{180, 140, 100, 18}, winB, pt, &st) == 1);
  assert(st.has_bounds && st.climbing);
  // Depth 1: enclosing list item -> accepted and stops climbing.
  assert(pt_eval_climb_step(1, "AXListItem", 1, PtRect{120, 130, 360, 48}, winB, pt, &st) == 1);
  assert(st.has_bounds && !st.climbing && st.bounds.w == 360.0 && st.bounds.h == 48.0);
  // Depth 2: scroll area rejected because climbing stopped.
  assert(pt_eval_climb_step(2, "AXScrollArea", 1, PtRect{50, 50, 600, 600}, winB, pt, &st) == 0);
  assert(st.bounds.w == 360.0);

  // Oversized leaf (>= 80% of window area) rejected as local bounds.
  PtClimbState big = {1, 0, {0, 0, 0, 0}};
  assert(pt_eval_climb_step(0, "AXGroup", 1, PtRect{0, 0, 950, 750}, winB, pt, &big) == 0);
  assert(!big.has_bounds);
}

static void test_json_escaping_utf8_and_16k_limit(void) {
  // UTF-8 multibyte truncation must never split a 3-byte Chinese character.
  const char *zh = "\xE4\xB8\xAD\xE6\x96\x87"; // "中文" (6 bytes)
  assert(pt_utf8_truncate_len(zh, 6, 4) == 3);
  assert(pt_utf8_truncate_len(zh, 6, 3) == 3);
  assert(pt_utf8_truncate_len(zh, 6, 2) == 0);

  PtBuf b;
  pt_buf_init(&b);
  pt_json_str(&b, "a\"b\\c\n\t\x01");
  assert(b.data && strcmp(b.data, "\"a\\\"b\\\\c\\n\\t\\u0001\"") == 0);
  pt_buf_free(&b);

  // 16 KiB budget enforcement trims siblings then halves oversized target value.
  PtPickPayload pay;
  memset(&pay, 0, sizeof(pay));
  pay.bundle_id = _strdup("win.code");
  pay.app_name = _strdup("VS Code");
  pay.window_title = _strdup("main.rs");
  pay.bounds = PtRect{10, 20, 300, 120};
  pay.target_role = _strdup("AXTextArea");
  pay.has_role = 1;
  pay.target_value = (char *)malloc(24001);
  memset(pay.target_value, 'x', 24000);
  pay.target_value[24000] = '\0';
  pay.has_value = 1;
  pay.siblings = (char **)calloc(5, sizeof(char *));
  for (int i = 0; i < 5; ++i) pay.siblings[i] = _strdup("sibling");
  pay.sibling_count = 5;

  long long out_len = 0;
  pay.target_selected = _strdup("selected snippet");
  pay.has_selected = 1;
  // PR 1 keeps editable=false and has_selection=false while still preserving target.selected_text.
  char *json_pr1 = pt_encode_pick_limited(&pay, 0, 0, &out_len);
  assert(json_pr1 != NULL && out_len > 0 && out_len <= 16384);
  assert(strstr(json_pr1, "\"editable\":false") != NULL);
  assert(strstr(json_pr1, "\"has_selection\":false") != NULL);
  assert(strstr(json_pr1, "\"selected_text\":\"selected snippet\"") != NULL);
  assert(pay.sibling_count == 0);
  free(json_pr1);
  // Editable selection path emits has_selection=true only when both editable flag and selected text exist.
  char *json_ed = pt_encode_pick_limited(&pay, 1, 1, &out_len);
  assert(json_ed != NULL && strstr(json_ed, "\"has_selection\":true") != NULL);
  free(json_ed);
  // Screenshot base64 is appended AFTER ScreenContext 16 KiB trimming so large PNGs are never stripped.
  char big_b64[20000];
  memset(big_b64, 'A', sizeof(big_b64) - 1);
  big_b64[sizeof(big_b64) - 1] = '\0';
  long long shot_len = 0;
  char *json_shot = pt_encode_pick_limited_ex(&pay, 0, 0, big_b64, &shot_len);
  assert(json_shot != NULL && shot_len > 20000 && strstr(json_shot, "\"screenshot_png_base64\":\"AAAA") != NULL);
  free(json_shot);
  pt_pick_payload_free(&pay);

  // Region abort & success JSON schema parity with point_mac.m.
  long long ab_len = 0;
  char *ab = pt_encode_region_abort_json(1, "password_manager", &ab_len);
  assert(ab && ab_len > 0 && strcmp(ab, "{\"aborted\":true,\"protected\":true,\"abortReason\":\"password_manager\"}") == 0);
  free(ab);
  long long ok_len = 0;
  char *ok = pt_encode_region_ok_json(42, "win.code", "VS Code", "main.cpp",
                                      PtRect{10, 20, 300, 200}, "iVBORw0KGgo=", "iconB64", &ok_len);
  assert(ok && ok_len > 0);
  assert(strstr(ok, "\"aborted\":false") && strstr(ok, "\"protected\":false") &&
         strstr(ok, "\"window_id\":42") && strstr(ok, "\"role\":\"AXRegion\"") &&
         strstr(ok, "\"screenshot_png_base64\":\"iVBORw0KGgo=\"") && strstr(ok, "\"icon\":\"iconB64\""));
  free(ok);
}

static uint16_t test_f32_to_f16(float f) {
  uint32_t b = 0;
  memcpy(&b, &f, sizeof(b));
  uint16_t sign = (uint16_t)((b >> 16) & 0x8000u);
  int exp = (int)((b >> 23) & 0xFFu) - 127 + 15;
  uint32_t mant = b & 0x007FFFFFu;
  if (exp <= 0) return sign;
  if (exp >= 31) return (uint16_t)(sign | 0x7C00u);
  return (uint16_t)(sign | ((uint16_t)exp << 10) | (uint16_t)(mant >> 13));
}

static int test_b64_val(unsigned char c) {
  if (c >= 'A' && c <= 'Z') return c - 'A';
  if (c >= 'a' && c <= 'z') return c - 'a' + 26;
  if (c >= '0' && c <= '9') return c - '0' + 52;
  if (c == '+') return 62;
  if (c == '/') return 63;
  return -1;
}

static uint8_t *test_base64_decode(const char *s, size_t *out_len) {
  size_t slen = strlen(s);
  assert(slen > 0 && (slen % 4) == 0);
  size_t pad = 0;
  if (slen >= 1 && s[slen - 1] == '=') pad++;
  if (slen >= 2 && s[slen - 2] == '=') pad++;
  size_t olen = (slen / 4) * 3 - pad;
  uint8_t *out = (uint8_t *)malloc(olen + 1);
  assert(out != NULL);
  size_t j = 0;
  for (size_t i = 0; i < slen; i += 4) {
    int a = test_b64_val((unsigned char)s[i]);
    int b = test_b64_val((unsigned char)s[i + 1]);
    int c = s[i + 2] == '=' ? 0 : test_b64_val((unsigned char)s[i + 2]);
    int d = s[i + 3] == '=' ? 0 : test_b64_val((unsigned char)s[i + 3]);
    assert(a >= 0 && b >= 0 && c >= 0 && d >= 0);
    uint32_t v = ((uint32_t)a << 18) | ((uint32_t)b << 12) | ((uint32_t)c << 6) | (uint32_t)d;
    if (j < olen) out[j++] = (uint8_t)((v >> 16) & 0xFFu);
    if (j < olen) out[j++] = (uint8_t)((v >> 8) & 0xFFu);
    if (j < olen) out[j++] = (uint8_t)(v & 0xFFu);
  }
  *out_len = olen;
  return out;
}

static void test_verify_png_exact(const char *b64, UINT *out_w, UINT *out_h, size_t *out_bytes) {
  static const uint8_t kSig[8] = {0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A};
  static const uint8_t kIend[12] = {0, 0, 0, 0, 'I', 'E', 'N', 'D', 0xAE, 0x42, 0x60, 0x82};
  size_t len = 0;
  uint8_t *raw = test_base64_decode(b64, &len);
  assert(len >= 33);
  assert(memcmp(raw, kSig, 8) == 0);
  assert(memcmp(raw + 12, "IHDR", 4) == 0);
  // IStream::Stat exact logical length guarantees zero trailing GlobalSize padding past IEND.
  assert(memcmp(raw + len - 12, kIend, 12) == 0);
  UINT w = ((UINT)raw[16] << 24) | ((UINT)raw[17] << 16) | ((UINT)raw[18] << 8) | (UINT)raw[19];
  UINT h = ((UINT)raw[20] << 24) | ((UINT)raw[21] << 16) | ((UINT)raw[22] << 8) | (UINT)raw[23];
  if (out_w) *out_w = w;
  if (out_h) *out_h = h;
  if (out_bytes) *out_bytes = len;
  free(raw);
}

static HWND test_slot_hwnds[8] = {NULL};

extern "C" void *mb_app_hwnd_of(int wid) {
  return (wid >= 0 && wid < 8) ? (void *)test_slot_hwnds[wid] : NULL;
}

static HWND test_lookup_slot(int wid) {
  return (HWND)mb_app_hwnd_of(wid);
}

static int test_owner_always_self(HWND h, DWORD) {
  return h != NULL;
}

// Minimal COM mocks for PtWgcFrameHandler late-frame arrival release verification.
struct MockWgcFrame final : public ABI::Windows::Graphics::Capture::IDirect3D11CaptureFrame,
                            public ABI::Windows::Foundation::IClosable {
  volatile LONG refs;
  int *closed_count;
  int *destroyed_flag;
  MockWgcFrame(int *cc, int *df) : refs(1), closed_count(cc), destroyed_flag(df) {}
  ~MockWgcFrame() {
    if (destroyed_flag) *destroyed_flag = 1;
  }
  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void **ppv) override {
    if (!ppv) return E_POINTER;
    *ppv = NULL;
    if (riid == IID_IUnknown || riid == IID_IInspectable ||
        riid == __uuidof(ABI::Windows::Graphics::Capture::IDirect3D11CaptureFrame)) {
      *ppv = static_cast<ABI::Windows::Graphics::Capture::IDirect3D11CaptureFrame *>(this);
      AddRef();
      return S_OK;
    }
    if (riid == __uuidof(ABI::Windows::Foundation::IClosable)) {
      *ppv = static_cast<ABI::Windows::Foundation::IClosable *>(this);
      AddRef();
      return S_OK;
    }
    return E_NOINTERFACE;
  }
  ULONG STDMETHODCALLTYPE AddRef() override { return (ULONG)InterlockedIncrement(&refs); }
  ULONG STDMETHODCALLTYPE Release() override {
    LONG n = InterlockedDecrement(&refs);
    if (n == 0) delete this;
    return (ULONG)n;
  }
  HRESULT STDMETHODCALLTYPE GetIids(ULONG *, IID **) override { return E_NOTIMPL; }
  HRESULT STDMETHODCALLTYPE GetRuntimeClassName(HSTRING *) override { return E_NOTIMPL; }
  HRESULT STDMETHODCALLTYPE GetTrustLevel(TrustLevel *) override { return E_NOTIMPL; }
  HRESULT STDMETHODCALLTYPE get_Surface(ABI::Windows::Graphics::DirectX::Direct3D11::IDirect3DSurface **) override { return E_NOTIMPL; }
  HRESULT STDMETHODCALLTYPE get_SystemRelativeTime(ABI::Windows::Foundation::TimeSpan *) override { return E_NOTIMPL; }
  HRESULT STDMETHODCALLTYPE get_ContentSize(ABI::Windows::Graphics::SizeInt32 *) override { return E_NOTIMPL; }
  HRESULT STDMETHODCALLTYPE Close() override {
    if (closed_count) (*closed_count)++;
    return S_OK;
  }
};

struct MockWgcPool final : public ABI::Windows::Graphics::Capture::IDirect3D11CaptureFramePool {
  volatile LONG refs;
  ABI::Windows::Graphics::Capture::IDirect3D11CaptureFrame *next_frame;
  explicit MockWgcPool(ABI::Windows::Graphics::Capture::IDirect3D11CaptureFrame *f) : refs(1), next_frame(f) {}
  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void **ppv) override {
    if (!ppv) return E_POINTER;
    *ppv = NULL;
    if (riid == IID_IUnknown || riid == IID_IInspectable ||
        riid == __uuidof(ABI::Windows::Graphics::Capture::IDirect3D11CaptureFramePool)) {
      *ppv = static_cast<ABI::Windows::Graphics::Capture::IDirect3D11CaptureFramePool *>(this);
      AddRef();
      return S_OK;
    }
    return E_NOINTERFACE;
  }
  ULONG STDMETHODCALLTYPE AddRef() override { return (ULONG)InterlockedIncrement(&refs); }
  ULONG STDMETHODCALLTYPE Release() override {
    LONG n = InterlockedDecrement(&refs);
    if (n == 0) delete this;
    return (ULONG)n;
  }
  HRESULT STDMETHODCALLTYPE GetIids(ULONG *, IID **) override { return E_NOTIMPL; }
  HRESULT STDMETHODCALLTYPE GetRuntimeClassName(HSTRING *) override { return E_NOTIMPL; }
  HRESULT STDMETHODCALLTYPE GetTrustLevel(TrustLevel *) override { return E_NOTIMPL; }
  HRESULT STDMETHODCALLTYPE Recreate(ABI::Windows::Graphics::DirectX::Direct3D11::IDirect3DDevice *,
                                     ABI::Windows::Graphics::DirectX::DirectXPixelFormat, INT32,
                                     ABI::Windows::Graphics::SizeInt32) override { return E_NOTIMPL; }
  HRESULT STDMETHODCALLTYPE TryGetNextFrame(ABI::Windows::Graphics::Capture::IDirect3D11CaptureFrame **out) override {
    if (!out) return E_POINTER;
    *out = next_frame;
    next_frame = NULL;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE add_FrameArrived(PtWgcFrameHandlerBase *, EventRegistrationToken *) override { return E_NOTIMPL; }
  HRESULT STDMETHODCALLTYPE remove_FrameArrived(EventRegistrationToken) override { return E_NOTIMPL; }
  HRESULT STDMETHODCALLTYPE CreateCaptureSession(ABI::Windows::Graphics::Capture::IGraphicsCaptureItem *,
                                                 ABI::Windows::Graphics::Capture::IGraphicsCaptureSession **) override { return E_NOTIMPL; }
  HRESULT STDMETHODCALLTYPE get_DispatcherQueue(ABI::Windows::System::IDispatcherQueue **) override { return E_NOTIMPL; }
};

static void test_cua_cursor_occlusion(void) {
  // The per-pixel cursor covers the screen and has no global LWA_ALPHA value.
  PtWinVisInfo layers[2] = {};
  PtWinVisInfo &cursor = layers[0];
  cursor.is_visible = cursor.has_rect = 1;
  cursor.phys_rect = RECT{0, 0, 1024, 768};
  cursor.style = WS_POPUP | WS_VISIBLE | WS_CLIPSIBLINGS;
  cursor.ex_style = WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW;
  layers[1].is_visible = layers[1].has_rect = 1;
  layers[1].phys_rect = RECT{234, 180, 790, 539};
  RECT region = {311, 265, 711, 445};
  const char *self = "C:\\Comma\\Comma.exe";
  int protected_layer = 0;

  cursor.is_trusted_cua_overlay = pt_is_trusted_cua_cursor_overlay_utf8(
      "Cua.AgentCursorOverlay", cursor.style, cursor.ex_style, self,
      "C:\\Comma\\resources\\native\\win32\\x64\\native\\windows\\cua-driver.exe");
  assert(cursor.is_trusted_cua_overlay && !pt_window_visible_for_role(&cursor, 0));
  assert(pt_eval_occlusion_layers(layers, 2, 1, region, &protected_layer) == 0 && !protected_layer);

  PtWinVisInfo protected_stack[] = {cursor, layers[1], layers[1]};
  protected_stack[1].is_password_manager = 1;
  assert(pt_eval_occlusion_layers(protected_stack, 3, 2, region, &protected_layer) == 1 && protected_layer);

  // Same class and styles from a different installation must still block the crop.
  cursor.is_trusted_cua_overlay = pt_is_trusted_cua_cursor_overlay_utf8(
      "Cua.AgentCursorOverlay", cursor.style, cursor.ex_style, self,
      "C:\\Other\\resources\\native\\win32\\x64\\native\\windows\\cua-driver.exe");
  assert(!cursor.is_trusted_cua_overlay && !pt_window_visible_for_role(&cursor, 0));
  assert(pt_eval_occlusion_layers(layers, 2, 1, region, &protected_layer) == 1 && !protected_layer);
}

static void test_region_geometry_hdr_lut_and_wic_png(void) {
  // Region clipping & 640x480 click focus bounds.
  PtRect winB = {100, 50, 1000, 800};
  PtRect clipped = {0, 0, 0, 0};
  assert(pt_clip_region_bounds(PtRect{50, 20, 200, 150}, winB, &clipped) == 1);
  assert(clipped.x == 100 && clipped.y == 50 && clipped.w == 150 && clipped.h == 120);
  assert(pt_clip_region_bounds(PtRect{50, 20, 10, 10}, winB, &clipped) == 0); // <12 DIP
  assert(pt_clip_region_bounds(PtRect{90, 50, 20, 50}, winB, &clipped) == 0); // intersection <12 DIP wide

  PtRect focus = {0, 0, 0, 0};
  assert(pt_click_focus_bounds(PtPoint{120, 70}, winB, &focus, 640.0, 480.0) == 1);
  assert(focus.x == 100 && focus.y == 50 && focus.w == 640 && focus.h == 480); // clamped to top-left
  assert(pt_click_focus_bounds(PtPoint{600, 450}, winB, &focus, 640.0, 480.0) == 1);
  assert(focus.x == 280 && focus.y == 210 && focus.w == 640 && focus.h == 480); // centered
  assert(pt_click_focus_bounds(PtPoint{50, 50}, winB, &focus, 640.0, 480.0) == 0); // outside window

  // Production visual-occlusion vs hit-testing logic (Round 1 P1-4):
  // 1) Click-through opaque WS_EX_LAYERED|WS_EX_TRANSPARENT (alpha=255) is skipped for mouse hit
  //    (for_occlusion=0) but MUST occlude visually (for_occlusion=1)!
  PtWinVisInfo click_through_hud = {1, 0, 0, WS_POPUP, WS_EX_LAYERED | WS_EX_TRANSPARENT, 1, LWA_ALPHA, 255, 0, 0, 0, 1, {150, 100, 300, 240}, 0, 0};
  assert(pt_window_visible_for_role(&click_through_hud, 0) == 0);
  assert(pt_window_visible_for_role(&click_through_hud, 1) == 1);
  // 2) Fully transparent LWA_ALPHA<=3 is skipped for both.
  PtWinVisInfo invisible_layered = {1, 0, 0, WS_POPUP, WS_EX_LAYERED | WS_EX_TRANSPARENT, 1, LWA_ALPHA, 0, 0, 0, 0, 1, {150, 100, 300, 240}, 0, 0};
  assert(pt_window_visible_for_role(&invisible_layered, 1) == 0);
  // 3) Exact slot HWND binding via mb_app_hwnd_of(wid) distinguishes two same-rect self popups (Round 2 P2-2).
  HWND ov_slot_hwnd = (HWND)(uintptr_t)0x5001;
  HWND qc_same_rect_hwnd = (HWND)(uintptr_t)0x5002;
  test_slot_hwnds[1] = ov_slot_hwnd;
  test_slot_hwnds[2] = qc_same_rect_hwnd;
  HWND bound_ov = pt_resolve_slot_hwnd_ex(1, test_lookup_slot, 1234, test_owner_always_self);
  assert(bound_ov == ov_slot_hwnd && bound_ov != qc_same_rect_hwnd);
  assert(pt_resolve_slot_hwnd_ex(0, test_lookup_slot, 1234, test_owner_always_self) == NULL);
  test_slot_hwnds[1] = NULL;
  test_slot_hwnds[2] = NULL;
  // Bound Point to Ask overlay is excluded from occlusion; same-rect Quick Chat popup on slot 2 STILL occludes!
  PtWinVisInfo bound_overlay = {1, 0, 0, WS_POPUP, WS_EX_LAYERED | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW, 0, 0, 255, 1, (bound_ov == ov_slot_hwnd), 0, 1, {0, 0, 1920, 1080}, 0, 0};
  PtWinVisInfo quick_chat = {1, 0, 0, WS_POPUP, WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW, 0, 0, 255, 1, (bound_ov == qc_same_rect_hwnd), 0, 1, {0, 0, 1920, 1080}, 0, 0};
  PtWinVisInfo target_win = {1, 0, 0, WS_OVERLAPPEDWINDOW, 0, 0, 0, 255, 0, 0, 0, 1, {100, 50, 900, 650}, 0, 0};
  PtWinVisInfo below_win = {1, 0, 0, WS_OVERLAPPEDWINDOW, 0, 0, 0, 255, 0, 0, 0, 1, {120, 80, 420, 380}, 0, 0};
  PtWinVisInfo missing_rect_win = {1, 0, 0, WS_OVERLAPPEDWINDOW, 0, 0, 0, 255, 0, 0, 0, 0, {0, 0, 0, 0}, 0, 0};
  PtWinVisInfo pw_occ = {1, 0, 0, WS_OVERLAPPEDWINDOW, 0, 0, 0, 255, 0, 0, 0, 1, {150, 100, 300, 240}, 1, 0};
  int occ_prot = 0;
  PtWinVisInfo stack_hud[4] = {bound_overlay, click_through_hud, target_win, below_win};
  assert(pt_eval_occlusion_layers(stack_hud, 4, 2, RECT{160, 110, 220, 170}, &occ_prot) == 1 && occ_prot == 0);
  assert(pt_eval_occlusion_layers(stack_hud, 4, 2, RECT{500, 350, 700, 500}, &occ_prot) == 0);
  PtWinVisInfo stack_qc[3] = {bound_overlay, quick_chat, target_win};
  assert(pt_eval_occlusion_layers(stack_qc, 3, 2, RECT{160, 110, 220, 170}, &occ_prot) == 1 && occ_prot == 0);
  // Missing rect on a visible higher window fails closed as protected occluder (matching production pt_occlusion_step).
  PtWinVisInfo stack_norect[2] = {missing_rect_win, target_win};
  assert(pt_eval_occlusion_layers(stack_norect, 2, 1, RECT{500, 350, 700, 500}, &occ_prot) == 1 && occ_prot == 1);
  PtWinVisInfo stack_pw[3] = {bound_overlay, pw_occ, target_win};
  assert(pt_eval_occlusion_layers(stack_pw, 3, 2, RECT{160, 110, 220, 170}, &occ_prot) == 1 && occ_prot == 1);

  // Mixed-DPI overlapping monitor binding, fractional 125%/175% overlay client-origin alignment,
  // bind-failure fail-closed, cross-edge off-screen rejection, & ambiguity rejection (Round 3 P2-1/P2-2):
  // Mon 1: [0..1920)x[0..1080) @ 1.0 -> DIP [0..1920)
  // Mon 2: [1920..5760)x[0..2160) @ 2.0 -> DIP [960..2880) (overlaps [960..1920)!)
  HMONITOR mon1 = (HMONITOR)(uintptr_t)0x1111;
  HMONITOR mon2 = (HMONITOR)(uintptr_t)0x2222;
  PtMonInfo mons[2] = {
      {mon1, {0, 0, 1920, 1080}, 1.0},
      {mon2, {1920, 0, 5760, 2160}, 2.0},
  };
  RECT ov_mon1 = {0, 2, 1920, 1080};
  RECT ov_mon2 = {1920, 4, 5760, 2160};
  PtOverlayBind bind_mon1 = {PT_BIND_OK, mons[0], 1, {0, 2, 1920, 1078}, ov_mon1};
  PtOverlayBind bind_mon2 = {PT_BIND_OK, mons[1], 1, {960, 2, 1920, 1078}, ov_mon2};
  PtOverlayBind bind_none;
  memset(&bind_none, 0, sizeof(bind_none));
  PtOverlayBind bind_failed;
  memset(&bind_failed, 0, sizeof(bind_failed));
  bind_failed.bind_state = PT_BIND_FAILED;
  size_t midx = 99;
  // Overlay on Mon 2 with 2 DIP top inset binds uniquely to Mon 2.
  assert(pt_match_monitor_for_overlay(mons, 2, PtRect{960, 2, 1920, 1078}, mon2, &midx) == 1 && midx == 1);
  PtMonInfo res_mon;
  RECT drag_phys = {0, 0, 0, 0};
  const char *merr = NULL;
  // Drag in overlapping DIP [1000..1200) bound to Mon 2 resolves strictly to Mon 2 physical [2000..2400)!
  assert(pt_resolve_region_on_monitors(mons, 2, &bind_mon2, PtRect{1000, 100, 200, 150}, &res_mon, &drag_phys, &merr) == 1);
  assert(res_mon.mon == mon2 && drag_phys.left == 2000 && drag_phys.top == 200 && drag_phys.right == 2400 && drag_phys.bottom == 500);
  // Explicit bind failure (PT_BIND_FAILED) NEVER falls back to unbound resolution -> rejects as target_changed!
  assert(pt_resolve_region_on_monitors(mons, 2, &bind_failed, PtRect{100, 100, 200, 150}, &res_mon, &drag_phys, &merr) == 0);
  assert(merr && strcmp(merr, "target_changed") == 0);
  // Cross-screen drag from Mon 1 (1700,850) to (2000,1150) has center (1850,1000) inside Mon 1,
  // but bottom-right [1700..1920)x[1080..1150) is off ALL displays -> MUST reject as bounds_invalid!
  assert(pt_resolve_region_on_monitors(mons, 2, &bind_mon1, PtRect{1700, 850, 300, 300}, &res_mon, &drag_phys, &merr) == 0);
  assert(merr && strcmp(merr, "bounds_invalid") == 0);
  // Drag extending into the 2 DIP top inset above the overlay -> rejected as bounds_invalid!
  assert(pt_resolve_region_on_monitors(mons, 2, &bind_mon1, PtRect{100, 0, 200, 100}, &res_mon, &drag_phys, &merr) == 0);
  assert(merr && strcmp(merr, "bounds_invalid") == 0);
  // Unbound drag in overlapping DIP [1000..1200) is ambiguous across Mon 1 and Mon 2 -> fail closed!
  assert(pt_resolve_region_on_monitors(mons, 2, &bind_none, PtRect{1000, 100, 200, 150}, &res_mon, &drag_phys, &merr) == 0);
  assert(merr && strcmp(merr, "bounds_invalid") == 0);
  // Unbound drag on Mon 1 spilling past bottom edge (y=1150 > 1080) -> rejected as bounds_invalid!
  assert(pt_resolve_region_on_monitors(mons, 2, &bind_none, PtRect{100, 950, 200, 200}, &res_mon, &drag_phys, &merr) == 0);
  assert(merr && strcmp(merr, "bounds_invalid") == 0);
  // Display scale change after bind -> fail closed with target_changed!
  PtMonInfo mons_changed[2] = {mons[0], {mon2, {1920, 0, 5760, 2160}, 1.5}};
  assert(pt_resolve_region_on_monitors(mons_changed, 2, &bind_mon2, PtRect{1000, 100, 200, 150}, &res_mon, &drag_phys, &merr) == 0);
  assert(merr && strcmp(merr, "target_changed") == 0);

  // Fractional 125% & 175% DPI top-edge and mid-overlay drags (Round 3 P2-1):
  // 125% primary [0..1920)x[0..1080), 2 DIP top inset -> Invar lround(2*1.25)=3 px actual client top!
  PtMonInfo mon125[1] = {{mon1, {0, 0, 1920, 1080}, 1.25}};
  PtOverlayBind bind125 = {PT_BIND_OK, mon125[0], 1, {0.0, 2.0, 1536.0, 862.0}, {0, 3, 1920, 1080}};
  // Top-edge drag starting at overlay client y=0..100 px (local DIP 0..80, global DIP y=2..82) -> exact [3, 103)!
  assert(pt_resolve_region_on_monitors(mon125, 1, &bind125, PtRect{80.0, 2.0, 160.0, 80.0}, &res_mon, &drag_phys, &merr) == 1);
  assert(drag_phys.left == 100 && drag_phys.top == 3 && drag_phys.right == 300 && drag_phys.bottom == 103);
  // Mid drag client y=100..200 px (local DIP 80..160, global DIP y=82..162) -> exact [103, 203), zero extra row!
  assert(pt_resolve_region_on_monitors(mon125, 1, &bind125, PtRect{80.0, 82.0, 160.0, 80.0}, &res_mon, &drag_phys, &merr) == 1);
  assert(drag_phys.left == 100 && drag_phys.top == 103 && drag_phys.right == 300 && drag_phys.bottom == 203);
  // 175% primary [0..1920)x[0..1080), 2 DIP top inset -> Invar lround(2*1.75)=4 px actual client top!
  PtMonInfo mon175[1] = {{mon1, {0, 0, 1920, 1080}, 1.75}};
  PtOverlayBind bind175 = {PT_BIND_OK, mon175[0], 1, {0.0, 2.0, 1920.0 / 1.75, 1080.0 / 1.75 - 2.0}, {0, 4, 1920, 1080}};
  // Top-edge drag client y=0..140 px (local DIP 0..80, global DIP y=2..82) -> exact [4, 144)!
  assert(pt_resolve_region_on_monitors(mon175, 1, &bind175, PtRect{80.0, 2.0, 160.0, 80.0}, &res_mon, &drag_phys, &merr) == 1);
  assert(drag_phys.left == 140 && drag_phys.top == 4 && drag_phys.right == 420 && drag_phys.bottom == 144);
  // Mid drag client y=100..200 px (local DIP 100/1.75..200/1.75) -> exact [104, 204)!
  assert(pt_resolve_region_on_monitors(mon175, 1, &bind175, PtRect{100.0 / 1.75, 2.0 + 100.0 / 1.75, 100.0 / 1.75, 100.0 / 1.75}, &res_mon, &drag_phys, &merr) == 1);
  assert(drag_phys.left == 100 && drag_phys.top == 104 && drag_phys.right == 200 && drag_phys.bottom == 204);

  // Local click & focus crop off-screen check (Round 2 P1): rejects overhang outside mon_rc!
  RECT vis_crop = {0, 0, 0, 0};
  assert(pt_visible_click_crop_phys(RECT{1600, 800, 2100, 1200}, mons[0].rc_phys, RECT{1700, 850, 1900, 1050}, &vis_crop) == 1);
  assert(vis_crop.left == 1700 && vis_crop.top == 850 && vis_crop.right == 1900 && vis_crop.bottom == 1050);
  assert(pt_visible_click_crop_phys(RECT{1600, 800, 2100, 1200}, mons[0].rc_phys, RECT{1700, 850, 1950, 1120}, &vis_crop) == 0);

  // Strict exact 1:1 WGC pixel crop (Round 1 P1-3): rejects truncated and resized frames!
  RECT px = {0, 0, 0, 0};
  assert(pt_compute_exact_pixel_crop_rect(RECT{100, 200, 1100, 1000}, RECT{200, 300, 500, 500},
                                          1000, 800, 1000, 800, 1000, 800, &px) == 1);
  assert(px.left == 100 && px.top == 100 && px.right == 400 && px.bottom == 300);
  // Truncated frame (content > pool or content > tex) -> rejected!
  assert(pt_compute_exact_pixel_crop_rect(RECT{100, 200, 1100, 1000}, RECT{200, 300, 500, 500},
                                          1000, 800, 1200, 800, 1000, 800, &px) == 0);
  assert(pt_compute_exact_pixel_crop_rect(RECT{100, 200, 1100, 1000}, RECT{200, 300, 500, 500},
                                          1000, 800, 1000, 800, 900, 800, &px) == 0);
  // Resized window (content != win_phys) -> rejected!
  assert(pt_compute_exact_pixel_crop_rect(RECT{100, 200, 1100, 1000}, RECT{200, 300, 500, 500},
                                          1004, 800, 1004, 800, 1004, 800, &px) == 0);
  // Crop outside win_phys -> rejected!
  assert(pt_compute_exact_pixel_crop_rect(RECT{100, 200, 1100, 1000}, RECT{90, 300, 500, 500},
                                          1000, 800, 1000, 800, 1000, 800, &px) == 0);
  UINT hw = 0, hh = 0;
  assert(pt_compute_half_size(1001, 501, &hw, &hh) == 1 && hw == 500 && hh == 250);
  assert(pt_compute_half_size(1, 1, &hw, &hh) == 0);
  assert(pt_is_chromium_d3d_child_class(L"Intermediate D3D Window") == 1);
  assert(pt_is_chromium_d3d_child_class(L"Chrome_RenderWidgetHostHWND") == 0);

  // Late WGC frame arrival closes (IClosable::Close) AND releases frame immediately (Round 2 P2-4).
  {
    PtWgcWaitState *wst = pt_wgc_wait_create();
    assert(wst != NULL);
    PtComPtr<PtWgcFrameHandlerBase> handler;
    handler.reset(new PtWgcFrameHandler(wst));
    int closed_early = 0, destroyed_early = 0;
    MockWgcFrame *f1 = new MockWgcFrame(&closed_early, &destroyed_early);
    PtComPtr<MockWgcPool> pool1;
    pool1.reset(new MockWgcPool(f1));
    assert(SUCCEEDED(handler->Invoke(pool1.p, NULL)));
    assert(WaitForSingleObject(wst->ev, 0) == WAIT_OBJECT_0);
    EnterCriticalSection(&wst->cs);
    wst->done = 1;
    ABI::Windows::Graphics::Capture::IDirect3D11CaptureFrame *taken = wst->frame;
    wst->frame = NULL;
    LeaveCriticalSection(&wst->cs);
    assert(taken == f1 && closed_early == 0);
    pt_wgc_close_obj(taken);
    taken->Release();
    assert(closed_early == 1 && destroyed_early == 1);
    // Second late frame arrives after done=1 -> must invoke IClosable::Close() AND destroy immediately!
    int closed_late = 0, destroyed_late = 0;
    MockWgcFrame *f2 = new MockWgcFrame(&closed_late, &destroyed_late);
    PtComPtr<MockWgcPool> pool2;
    pool2.reset(new MockWgcPool(f2));
    assert(SUCCEEDED(handler->Invoke(pool2.p, NULL)));
    assert(closed_late == 1 && destroyed_late == 1 && wst->frame == NULL);
    handler.reset();
    pt_wgc_wait_release(wst);
  }

  // HDR FP16 -> sRGB 8-bit LUT (white = 3.45 = 276 nits SDR white on HDR display).
  uint8_t *lut = (uint8_t *)malloc(65536);
  assert(lut != NULL);
  pt_hdr_build_lut(3.45f, lut);
  assert(lut[0x0000] == 0);       // +0.0
  assert(lut[0x8000] == 0);       // -0.0
  assert(lut[0x7E00] == 0);       // NaN
  assert(lut[0x7C00] == 255);     // +Inf
  assert(lut[0xFC00] == 0);       // -Inf
  assert(lut[test_f32_to_f16(-0.5f)] == 0);
  assert(lut[test_f32_to_f16(3.45f)] >= 254);
  assert(lut[test_f32_to_f16(8.0f)] == 255);
  uint8_t mid = lut[test_f32_to_f16(0.214f * 3.45f)];
  assert(mid >= 124 && mid <= 130);
  uint16_t src_px[4] = {test_f32_to_f16(3.45f), test_f32_to_f16(0.0f), test_f32_to_f16(0.214f * 3.45f), test_f32_to_f16(0.0f)};
  uint8_t dst_px[4] = {0, 0, 0, 0};
  pt_convert_fp16_row_to_bgra8(src_px, dst_px, 1, lut);
  assert(dst_px[0] == mid && dst_px[1] == 0 && dst_px[2] >= 254 && dst_px[3] == 255);
  free(lut);

  // WIC PNG encoding: verify exact IStream::Stat logical byte length (zero trailing bytes past IEND),
  // decoded IHDR dimensions, >4 MiB half-size downsample, and 3-halving-still-over-cap rejection!
  comma_point_begin_session();
  comma_point_generation(11);
  uint8_t small_bgra[16 * 16 * 4];
  memset(small_bgra, 0xCC, sizeof(small_bgra));
  const char *enc_reason = NULL;
  char *small_b64 = pt_encode_screenshot_bgra_png_b64(small_bgra, 16, 16, 11, &enc_reason);
  assert(small_b64 != NULL);
  UINT dw = 0, dh = 0;
  size_t dlen = 0;
  test_verify_png_exact(small_b64, &dw, &dh, &dlen);
  assert(dw == 16 && dh == 16 && dlen > 33 && dlen < 4096);
  free(small_b64);

  // Build an incompressible 1400x1400 pseudo-random RGBA bitmap (>4 MiB raw PNG) to force WIC downsample.
  const UINT bw = 1400, bh = 1400;
  uint8_t *noisy = (uint8_t *)malloc((size_t)bw * bh * 4);
  assert(noisy != NULL);
  uint32_t rng = 0x12345678u;
  for (size_t i = 0; i < (size_t)bw * bh; ++i) {
    rng = rng * 1664525u + 1013904223u;
    noisy[i * 4 + 0] = (uint8_t)(rng & 0xFFu);
    noisy[i * 4 + 1] = (uint8_t)((rng >> 8) & 0xFFu);
    noisy[i * 4 + 2] = (uint8_t)((rng >> 16) & 0xFFu);
    noisy[i * 4 + 3] = 255;
  }
  char *down_b64 = pt_encode_screenshot_bgra_png_b64(noisy, bw, bh, 11, &enc_reason);
  assert(down_b64 != NULL);
  test_verify_png_exact(down_b64, &dw, &dh, &dlen);
  assert(dw == 700 && dh == 700 && dlen > 0 && dlen <= 4 * 1024 * 1024);
  free(down_b64);
  // Prove all 3 halvings run (1400 -> 700 -> 350 -> 175): 150 KiB cap rejects 350x350 (~360 KiB)
  // and succeeds ONLY on the 3rd halving (175x175, ~92 KiB)!
  char *third_b64 = pt_encode_screenshot_bgra_png_b64_cap(noisy, bw, bh, 11, 150 * 1024, &enc_reason);
  assert(third_b64 != NULL);
  UINT dw3 = 0, dh3 = 0;
  size_t dlen3 = 0;
  test_verify_png_exact(third_b64, &dw3, &dh3, &dlen3);
  assert(dw3 == 175 && dh3 == 175 && dlen3 > 0 && dlen3 <= 150 * 1024);
  free(third_b64);
  // Cap 1 byte smaller than the 3rd halving result -> must return NULL (never a 4th halving)!
  char *over_b64 = pt_encode_screenshot_bgra_png_b64_cap(noisy, bw, bh, 11, dlen3 - 1, &enc_reason);
  assert(over_b64 == NULL);
  // Ended session (-1) with unchanged gen refuses PNG encoding immediately (Round 2 P2-1).
  comma_point_end_session();
  assert(pt_encode_screenshot_bgra_png_b64(small_bgra, 16, 16, 11, &enc_reason) == NULL);
  free(noisy);
}

static void test_live_c_abi_fail_closed_and_metadata(void) {
  assert(comma_point_request_permissions() == 0);
  comma_point_generation(7);

  long long rlen = 0;
  // Invalid (<12 DIP) region bounds fail closed with bounds_invalid.
  comma_point_begin_session();
  char *reg_bad = comma_point_read_region(7, 0, 10, 10, 4, 4, &rlen);
  assert(reg_bad && rlen > 0 && strstr(reg_bad, "\"aborted\":true") && strstr(reg_bad, "\"bounds_invalid\""));
  comma_point_free(reg_bad);
  // Stale generation returns NULL.
  assert(comma_point_read_region(999, 0, 10, 10, 100, 100, &rlen) == NULL && rlen == 0);
  comma_point_end_session();
  // Controlled-target click active -> ended (-1) transition at unchanged gen (Round 3 P2-3):
  // Prove active session produces non-empty output and ending session (-1) rejects entry AND discards
  // already-serialized click output with len=0 for BOTH local (mode=1) and window-only (mode=2) clicks!
  comma_point_begin_session();
  assert(pt_read_entry_allowed(1, pt_current(7), pt_session_active()) == 1);
  assert(pt_read_entry_allowed(2, pt_current(7), pt_session_active()) == 1);
  char *active_m1 = _strdup("{\"target\":{\"role\":\"AXButton\"},\"screenshot_png_base64\":\"AA==\"}");
  long long active_len1 = (long long)strlen(active_m1);
  pt_finalize_read_output(1, pt_current(7), pt_session_active(), &active_m1, &active_len1);
  assert(active_m1 != NULL && active_len1 > 0);
  char *active_m2 = _strdup("{\"target\":{\"bounds\":{\"x\":0}},\"screenshot_png_base64\":\"AA==\"}");
  long long active_len2 = (long long)strlen(active_m2);
  pt_finalize_read_output(2, pt_current(7), pt_session_active(), &active_m2, &active_len2);
  assert(active_m2 != NULL && active_len2 > 0);
  // Now end session (-1) WITHOUT bumping gen (pt_current(7) stays 1!):
  comma_point_end_session();
  assert(pt_current(7) == 1 && pt_session_active() == 0);
  assert(pt_read_entry_allowed(1, pt_current(7), pt_session_active()) == 0);
  assert(pt_read_entry_allowed(2, pt_current(7), pt_session_active()) == 0);
  pt_finalize_read_output(1, pt_current(7), pt_session_active(), &active_m1, &active_len1);
  assert(active_m1 == NULL && active_len1 == 0);
  pt_finalize_read_output(2, pt_current(7), pt_session_active(), &active_m2, &active_len2);
  assert(active_m2 == NULL && active_len2 == 0);
  // Positive overlay slot whose mb_app_hwnd_of(wid) lookup fails marks bind_state=PT_BIND_FAILED
  // (never exempts any HWND and never falls back to unbound full-screen region capture!).
  comma_point_begin_session();
  comma_point_bind_screen(0, 5, 0.0, 2.0, 1920.0, 1078.0);
  comma_point_prepare_region(7, 100.0, 100.0, 200.0, 150.0);
  char *reg_bind_fail = comma_point_read_region(7, 0, 100.0, 100.0, 200.0, 150.0, &rlen);
  assert(reg_bind_fail && rlen > 0 && strstr(reg_bind_fail, "\"aborted\":true") && strstr(reg_bind_fail, "\"target_changed\""));
  comma_point_free(reg_bind_fail);
  comma_point_end_session();
  // Inactive/ended session (-1) fails closed on BOTH click modes AND region capture without relying on gen bump.
  long long click_len = -1;
  assert(comma_point_read(7, 10, 10, 1, 1, 1, 0, 0, 100, 40, &click_len) == NULL && click_len == 0);
  click_len = -1;
  assert(comma_point_read(7, 10, 10, 2, 1, 1, 0, 0, 800, 600, &click_len) == NULL && click_len == 0);
  char *reg_closed = comma_point_read_region(7, 0, 10, 10, 100, 100, &rlen);
  assert(reg_closed && rlen > 0 && strstr(reg_closed, "\"aborted\":true") && strstr(reg_closed, "\"session_closed\""));
  comma_point_free(reg_closed);

  // Read-only monitor HDR/ACM probe returns a valid color mode and white >= 1.0.
  HMONITOR prim = MonitorFromPoint(POINT{0, 0}, MONITOR_DEFAULTTOPRIMARY);
  float white = 0.0f;
  int cmode = pt_monitor_hdr_mode(prim, &white);
  assert(cmode >= PT_COLOR_SDR && cmode <= PT_COLOR_HDR && white >= 1.0f);

  // Verify real C ABI comma_point_fill_back fail-closed guards (zero clipboard or SendInput side effects):
  long long flen = 0;
  // Ended session (-1) returns window_changed.
  char *fill_closed = comma_point_fill_back(7, 1, 1, 10, 10, 100, 24, "hi", 2, &flen);
  assert(fill_closed && flen > 0 && strstr(fill_closed, "\"ok\":false") && strstr(fill_closed, "\"window_changed\""));
  comma_point_free(fill_closed);
  // Active session with invalid args / bad UTF-8 / nonexistent window fails closed before clipboard/SendInput.
  comma_point_begin_session();
  char *fill_bad_arg = comma_point_fill_back(7, 0, 1, 10, 10, 100, 24, "hi", 2, &flen);
  assert(fill_bad_arg && flen > 0 && strstr(fill_bad_arg, "\"ok\":false") && strstr(fill_bad_arg, "\"target_not_editable\""));
  comma_point_free(fill_bad_arg);
  const char bad_utf8[3] = {(char)0xFF, (char)0xFE, 0};
  char *fill_bad_utf8 = comma_point_fill_back(7, 1, 1, 10, 10, 100, 24, bad_utf8, 2, &flen);
  assert(fill_bad_utf8 && flen > 0 && strstr(fill_bad_utf8, "\"ok\":false") && strstr(fill_bad_utf8, "\"write_failed\""));
  comma_point_free(fill_bad_utf8);
  char *fill_missing = comma_point_fill_back(7, 999999, 0x7FFFFFFEu, 10, 10, 100, 24, "hi", 2, &flen);
  assert(fill_missing && flen > 0 && strstr(fill_missing, "\"ok\":false") && strstr(fill_missing, "\"window_changed\""));
  comma_point_free(fill_missing);
  pt_revoke_session();
  char *fill_locked = comma_point_fill_back(7, 1, 1, 10, 10, 100, 24, "hi", 2, &flen);
  assert(fill_locked && flen > 0 && strstr(fill_locked, "\"ok\":false") && strstr(fill_locked, "\"locked\""));
  comma_point_free(fill_locked);
  comma_point_end_session();

  long long ilen = 0;
  assert(comma_point_app_icon("../bad", &ilen) == NULL && ilen == 0);
  assert(comma_point_app_icon("win.unknown", &ilen) == NULL && ilen == 0);

  // Verify cursor & display query return valid finite geometry on Windows.
  double cx = 0, cy = 0;
  if (comma_point_cursor(&cx, &cy)) {
    assert(isfinite(cx) && isfinite(cy));
    double disp[8] = {0};
    assert(comma_point_display(cx, cy, disp) == 1);
    assert(disp[2] > 0.0 && disp[3] > 0.0 && disp[6] > 0.0 && disp[7] > 0.0);
  }

  // Verify WIC PNG encoding of a real system exe icon produces valid PNG base64 (starts with iVBORw0KGgo).
  char *np_icon = pt_extract_exe_icon_png_b64(L"C:\\Windows\\System32\\notepad.exe");
  if (GetFileAttributesW(L"C:\\Windows\\System32\\notepad.exe") != INVALID_FILE_ATTRIBUTES) {
    assert(np_icon != NULL && strncmp(np_icon, "iVBORw0KGgo", 11) == 0);
  }
  free(np_icon);

  // Verify revocation latch semantics (lock/unlock/disconnect revokes until fresh begin_session) and comma_point_read fail-closed.
  comma_point_begin_session();
  assert(comma_point_revoked() == 0);
  long long r_stale = -1;
  assert(comma_point_read(999 /* stale gen */, 10, 10, 0, 0, 0, 0, 0, 0, 0, &r_stale) == NULL && r_stale == 0);
  pt_revoke_session();
  assert(comma_point_revoked() == 1);
  assert(comma_point_is_screen_locked() == 1);
  long long r_locked = -1;
  assert(comma_point_read(7, 10, 10, 0, 0, 0, 0, 0, 0, 0, &r_locked) == NULL && r_locked == 0);
  long long reg_locked_len = 0;
  char *reg_locked = comma_point_read_region(7, 0, 10, 10, 200, 150, &reg_locked_len);
  assert(reg_locked && reg_locked_len > 0 && strstr(reg_locked, "\"aborted\":true") && strstr(reg_locked, "\"locked\""));
  comma_point_free(reg_locked);
  comma_point_end_session();
  // Re-begin after end_session re-arms session when desktop is unlocked.
  comma_point_begin_session();
  assert(comma_point_revoked() == 0);
  comma_point_end_session();
}

// ---- Mock Win32 clipboard API exercising real pt_win_clip_{snapshot,write_temp,restore}_ops ----

struct MockWin32ClipEntry {
  UINT fmt;
  char name[128];
  uint8_t data[256];
  size_t len;
  int fail_name;
  int fail_zero_size;
  int return_ok_with_zero_len;
};

struct MockWin32ClipState {
  MockWin32ClipEntry entries[16];
  size_t count;
  DWORD seq;
  int is_open;
  int open_calls;
  int empty_calls;
  int close_calls;
  int read_calls_text;
  int wrote_text_during_temp;
  int secret_ever_published;
  int write_while_closed;
  int fail_write_fmt;
  int fail_write_once;
  int fail_enum_at_end;
  int fail_reg_formats;
  int last_restore_valid;
  DWORD last_restore_seq;
};

static int mc_open(void *v, HWND) {
  // Deliberately does NOT reject NULL owner so tests prove pt_win_clip_*_ops entry guards reject it first.
  MockWin32ClipState *s = (MockWin32ClipState *)v;
  s->open_calls++;
  s->is_open = 1;
  return 1;
}
static void mc_close(void *v) {
  MockWin32ClipState *s = (MockWin32ClipState *)v;
  s->is_open = 0;
  s->close_calls++;
}
static DWORD mc_seq(void *v) { return ((MockWin32ClipState *)v)->seq; }
static int mc_empty(void *v) {
  MockWin32ClipState *s = (MockWin32ClipState *)v;
  s->empty_calls++;
  s->count = 0;
  s->seq++;
  return 1;
}
static UINT mc_enum(void *v, UINT prev, DWORD *out_err) {
  MockWin32ClipState *s = (MockWin32ClipState *)v;
  if (out_err) *out_err = ERROR_SUCCESS;
  if (prev == 0) {
    if (s->count > 0) return s->entries[0].fmt;
    if (s->fail_enum_at_end && out_err) *out_err = ERROR_INVALID_HANDLE;
    return 0;
  }
  for (size_t i = 0; i < s->count; ++i) {
    if (s->entries[i].fmt == prev) {
      if (i + 1 < s->count) return s->entries[i + 1].fmt;
      if (s->fail_enum_at_end && out_err) *out_err = ERROR_INVALID_HANDLE;
      return 0;
    }
  }
  return 0;
}
static int mc_get_name(void *v, UINT fmt, char *out_utf8, size_t cap) {
  MockWin32ClipState *s = (MockWin32ClipState *)v;
  for (size_t i = 0; i < s->count; ++i) {
    if (s->entries[i].fmt == fmt) {
      if (s->entries[i].fail_name || !s->entries[i].name[0]) return 0;
      snprintf(out_utf8, cap, "%s", s->entries[i].name);
      return 1;
    }
  }
  return 0;
}
static int mc_read_bytes(void *v, UINT fmt, size_t max_bytes,
                         uint8_t **out_data, size_t *out_len, const char **err_out) {
  MockWin32ClipState *s = (MockWin32ClipState *)v;
  if (fmt == CF_UNICODETEXT) s->read_calls_text++;
  for (size_t i = 0; i < s->count; ++i) {
    if (s->entries[i].fmt == fmt) {
      if (s->entries[i].return_ok_with_zero_len) {
        // Exercises pt_win_clip_snapshot_ops's own blen==0 rejection even if reader returns ok.
        *out_data = (uint8_t *)malloc(1);
        *out_len = 0;
        return 1;
      }
      if (s->entries[i].fail_zero_size || s->entries[i].len == 0) {
        if (err_out) *err_out = "clipboard_changed";
        return 0;
      }
      if (s->entries[i].len > max_bytes) {
        if (err_out) *err_out = "clipboard_too_large";
        return 0;
      }
      uint8_t *buf = (uint8_t *)malloc(s->entries[i].len);
      memcpy(buf, s->entries[i].data, s->entries[i].len);
      *out_data = buf;
      *out_len = s->entries[i].len;
      return 1;
    }
  }
  if (err_out) *err_out = "clipboard_changed";
  return 0;
}
static int mc_write_bytes(void *v, UINT fmt, const void *data, size_t len) {
  MockWin32ClipState *s = (MockWin32ClipState *)v;
  if (!s->is_open) s->write_while_closed++;
  if (s->fail_write_fmt != 0 && (UINT)s->fail_write_fmt == fmt) {
    if (s->fail_write_once) {
      s->fail_write_fmt = 0;
      s->fail_write_once = 0;
    }
    return 0;
  }
  if (fmt == CF_UNICODETEXT) {
    s->wrote_text_during_temp++;
    if (len >= 12 && memcmp(data, L"SECRET", 12) == 0) s->secret_ever_published = 1;
  }
  if (s->count >= 16 || len > 256) return 0;
  MockWin32ClipEntry *e = &s->entries[s->count++];
  memset(e, 0, sizeof(*e));
  e->fmt = fmt;
  if (fmt == 0xC100) snprintf(e->name, sizeof(e->name), "%s", PT_INTERNAL_CLIPBOARD_RESTORE_TYPE);
  else if (fmt == 0xC101) snprintf(e->name, sizeof(e->name), "ExcludeClipboardContentFromMonitorProcessing");
  else if (fmt == 0xC102) snprintf(e->name, sizeof(e->name), "CanIncludeInClipboardHistory");
  else if (fmt == 0xC103) snprintf(e->name, sizeof(e->name), "CanUploadClipboardToCloudClipboard");
  memcpy(e->data, data, len);
  e->len = len;
  s->seq++;
  return 1;
}
static PtWinClipFormats mc_get_formats(void *v) {
  MockWin32ClipState *s = (MockWin32ClipState *)v;
  if (s->fail_reg_formats) return PtWinClipFormats{0xC100, 0xC101, 0, 0xC103};
  return PtWinClipFormats{0xC100, 0xC101, 0xC102, 0xC103};
}
static int mc_matches_last(void *v, DWORD seq) {
  MockWin32ClipState *s = (MockWin32ClipState *)v;
  return s->last_restore_valid && s->last_restore_seq == seq;
}
static void mc_record_last(void *v, int valid, DWORD seq) {
  MockWin32ClipState *s = (MockWin32ClipState *)v;
  s->last_restore_valid = valid ? 1 : 0;
  s->last_restore_seq = valid ? seq : 0;
}

static void mc_add(MockWin32ClipState *s, UINT fmt, const char *name, const void *data, size_t len) {
  MockWin32ClipEntry *e = &s->entries[s->count++];
  memset(e, 0, sizeof(*e));
  e->fmt = fmt;
  if (name) snprintf(e->name, sizeof(e->name), "%s", name);
  if (data && len > 0) memcpy(e->data, data, len);
  e->len = len;
}

static const MockWin32ClipEntry *mc_find(const MockWin32ClipState *s, UINT fmt) {
  for (size_t i = 0; i < s->count; ++i) {
    if (s->entries[i].fmt == fmt) return &s->entries[i];
  }
  return NULL;
}

static void test_real_win32_clipboard_engine(void) {
  HWND fake_owner = (HWND)(uintptr_t)0xBEEF;
  MockWin32ClipState st;
  PtWin32ClipApi api = {
      &st, mc_open, mc_close, mc_seq, mc_empty, mc_enum, mc_get_name,
      mc_read_bytes, mc_write_bytes, mc_get_formats, mc_matches_last, mc_record_last,
  };
  const char *err = NULL;
  PtClipSnapshot snap;

  // P1-4: NULL owner HWND MUST fail in pt_win_clip_*_ops BEFORE open_clip / EmptyClipboard!
  memset(&st, 0, sizeof(st));
  st.seq = 10;
  mc_add(&st, CF_UNICODETEXT, NULL, L"KEEP", 10);
  assert(pt_win_clip_snapshot_ops(&api, NULL, &snap, &err) == 0 && strcmp(err, "clipboard_changed") == 0);
  assert(st.open_calls == 0 && st.empty_calls == 0);
  int has_owned = 0, rolled_back = 0;
  DWORD owned_seq = 0;
  memset(&snap, 0, sizeof(snap));
  snap.initial_seq = 10;
  assert(pt_win_clip_write_temp_ops(&api, NULL, &snap, L"X", 1, &has_owned, &owned_seq, &rolled_back, &err) == 0);
  assert(st.open_calls == 0 && st.empty_calls == 0);
  assert(pt_win_clip_restore_ops(&api, NULL, &snap, 10) == 0 && st.open_calls == 0 && st.empty_calls == 0);

  // P1-5: EnumClipboardFormats error on 0 fails closed with clipboard_changed.
  memset(&st, 0, sizeof(st));
  st.seq = 11;
  st.fail_enum_at_end = 1;
  mc_add(&st, CF_UNICODETEXT, NULL, L"OLD", 8);
  assert(pt_win_clip_snapshot_ops(&api, fake_owner, &snap, &err) == 0 && strcmp(err, "clipboard_changed") == 0);

  // P1-5: GlobalSize==0 rejected both when reader fails AND when reader returns ok with len==0 (W:blen==0 guard).
  memset(&st, 0, sizeof(st));
  st.seq = 12;
  mc_add(&st, CF_UNICODETEXT, NULL, L"OLD", 8);
  st.entries[0].fail_zero_size = 1;
  assert(pt_win_clip_snapshot_ops(&api, fake_owner, &snap, &err) == 0 && strcmp(err, "clipboard_changed") == 0);
  st.entries[0].fail_zero_size = 0;
  st.entries[0].return_ok_with_zero_len = 1;
  assert(pt_win_clip_snapshot_ops(&api, fake_owner, &snap, &err) == 0 && strcmp(err, "clipboard_changed") == 0);

  // P1-5: Sensitive format appearing LAST MUST fail BEFORE reading CF_UNICODETEXT (zero delayed-render reads!).
  memset(&st, 0, sizeof(st));
  st.seq = 13;
  mc_add(&st, CF_UNICODETEXT, NULL, L"DELAYED-BIG", 24);
  mc_add(&st, 0xC200, "Clipboard Viewer Ignore", "\x00", 1);
  assert(pt_win_clip_snapshot_ops(&api, fake_owner, &snap, &err) == 0 && strcmp(err, "clipboard_sensitive") == 0);
  assert(st.read_calls_text == 0);

  // P1-5: Unreadable registered format name fails closed as clipboard_sensitive.
  memset(&st, 0, sizeof(st));
  st.seq = 14;
  mc_add(&st, 0xC201, "", "\x01", 1);
  st.entries[0].fail_name = 1;
  assert(pt_win_clip_snapshot_ops(&api, fake_owner, &snap, &err) == 0 && strcmp(err, "clipboard_sensitive") == 0);

  // P1-6: Missing registered protection format fails write BEFORE EmptyClipboard!
  memset(&st, 0, sizeof(st));
  st.seq = 15;
  st.fail_reg_formats = 1;
  mc_add(&st, CF_UNICODETEXT, NULL, L"OLD", 8);
  assert(pt_win_clip_snapshot_ops(&api, fake_owner, &snap, &err) == 0 && strcmp(err, "write_failed") == 0);
  snap.initial_seq = 15;
  assert(pt_win_clip_write_temp_ops(&api, fake_owner, &snap, L"NEW", 3, &has_owned, &owned_seq, &rolled_back, &err) == 0);
  assert(st.empty_calls == 0);

  // P1-6 Case A: Single-shot flag write failure (can_cloud) -> NEVER writes SECRET-AI, rolls back ORIG IN-LOCK!
  memset(&st, 0, sizeof(st));
  st.seq = 20;
  mc_add(&st, CF_UNICODETEXT, NULL, L"ORIG", 10);
  assert(pt_win_clip_snapshot_ops(&api, fake_owner, &snap, &err) == 1 && snap.count == 1);
  st.close_calls = 0;
  st.wrote_text_during_temp = 0;
  st.secret_ever_published = 0;
  st.write_while_closed = 0;
  st.fail_write_fmt = 0xC103;
  st.fail_write_once = 1;
  assert(pt_win_clip_write_temp_ops(&api, fake_owner, &snap, L"SECRET-AI", 9, &has_owned, &owned_seq, &rolled_back, &err) == 0);
  assert(strcmp(err, "write_failed") == 0 && rolled_back == 1 && has_owned == 0);
  assert(st.close_calls == 1 && st.is_open == 0 && st.write_while_closed == 0);
  assert(st.secret_ever_published == 0 && st.wrote_text_during_temp == 1);
  const MockWin32ClipEntry *orig_e = mc_find(&st, CF_UNICODETEXT);
  assert(orig_e && orig_e->len == 10 && memcmp(orig_e->data, L"ORIG", 10) == 0);
  assert(st.last_restore_valid == 1 && st.last_restore_seq == st.seq);
  pt_clip_snapshot_free(&snap);

  // P1-6 Case B: Single-shot CF_UNICODETEXT write failure (all 3 flags wrote) -> rolls back ORIG IN-LOCK!
  memset(&st, 0, sizeof(st));
  st.seq = 25;
  mc_add(&st, CF_UNICODETEXT, NULL, L"ORIG", 10);
  assert(pt_win_clip_snapshot_ops(&api, fake_owner, &snap, &err) == 1 && snap.count == 1);
  st.close_calls = 0;
  st.wrote_text_during_temp = 0;
  st.secret_ever_published = 0;
  st.write_while_closed = 0;
  st.fail_write_fmt = CF_UNICODETEXT;
  st.fail_write_once = 1;
  assert(pt_win_clip_write_temp_ops(&api, fake_owner, &snap, L"SECRET-AI", 9, &has_owned, &owned_seq, &rolled_back, &err) == 0);
  assert(strcmp(err, "write_failed") == 0 && rolled_back == 1 && has_owned == 0);
  assert(st.close_calls == 1 && st.is_open == 0 && st.write_while_closed == 0 && st.secret_ever_published == 0);
  orig_e = mc_find(&st, CF_UNICODETEXT);
  assert(orig_e && orig_e->len == 10 && memcmp(orig_e->data, L"ORIG", 10) == 0);
  assert(st.last_restore_valid == 1 && st.last_restore_seq == st.seq);
  pt_clip_snapshot_free(&snap);

  // P1-6 Case C: Persistent flag failure -> rollback ALSO fails and reports rolled_back=0, last_restore_valid=0!
  memset(&st, 0, sizeof(st));
  st.seq = 28;
  mc_add(&st, CF_UNICODETEXT, NULL, L"ORIG", 10);
  assert(pt_win_clip_snapshot_ops(&api, fake_owner, &snap, &err) == 1);
  st.close_calls = 0;
  st.fail_write_fmt = 0xC103;
  st.fail_write_once = 0;
  assert(pt_win_clip_write_temp_ops(&api, fake_owner, &snap, L"SECRET-AI", 9, &has_owned, &owned_seq, &rolled_back, &err) == 0);
  assert(strcmp(err, "write_failed") == 0 && rolled_back == 0 && has_owned == 0);
  assert(st.close_calls == 1 && st.last_restore_valid == 0);
  pt_clip_snapshot_free(&snap);

  // P1-6 Case D: Full round-trip + second fill-back on our own restored seq + external spoof rejection!
  memset(&st, 0, sizeof(st));
  st.seq = 30;
  mc_add(&st, CF_UNICODETEXT, NULL, L"ORIG", 10);
  assert(pt_win_clip_snapshot_ops(&api, fake_owner, &snap, &err) == 1);
  assert(pt_win_clip_write_temp_ops(&api, fake_owner, &snap, L"TEMP-AI", 7, &has_owned, &owned_seq, &rolled_back, &err) == 1);
  assert(has_owned == 1 && owned_seq == st.seq);
  assert(pt_win_clip_restore_ops(&api, fake_owner, &snap, owned_seq) == 1);
  assert(st.last_restore_valid == 1 && st.last_restore_seq == st.seq);
  pt_clip_snapshot_free(&snap);

  // Second fill-back on OUR OWN restored clipboard (seq == last_restore_seq + marker) SUCCEEDS!
  assert(pt_win_clip_snapshot_ops(&api, fake_owner, &snap, &err) == 1 && snap.count == 1);
  assert(memcmp(snap.items[0].data, L"ORIG", 10) == 0);
  pt_clip_snapshot_free(&snap);

  // External app re-copies clipboard carrying our marker name + ExcludeMonitor (seq != last_restore_seq) -> REJECTED!
  st.seq += 1;
  assert(pt_win_clip_snapshot_ops(&api, fake_owner, &snap, &err) == 0 && strcmp(err, "clipboard_sensitive") == 0);
}

struct MockFillEl {
  int id;
  int props_ok;
  PtWinEditableProps props;
  MockFillEl *parent;
  PtRuntimeId rid;
  PtWinEditableSnapshot snap;
  int refs;
};

struct MockFillCtx {
  ULONGLONG now;
  int screen_locked;
  int session_revoked;
  int current_gen;
  int foreground;
  int missing_saved_target;
  int uipi_blocked;
  int is_pw_mgr;
  int ime_active;
  int mods_clear;
  int settle_polls_before_focus;
  int focus_polls;
  int jump_to_b_on_final;
  int switch_fg_in_second_capture;
  int jump_to_b_in_second_capture;
  int switch_fg_in_confirm_fast;
  ULONGLONG confirm_fast_lag_ms;
  int jump_to_b_in_confirm_fast_after_match;
  int ime_calls;
  int confirm_fast_calls;
  int ime_before_confirm_ok;
  int capture_calls;
  int collapse_sel_before_paste;
  int auto_select_all_on_focus;
  int cancel_after_ctrl_v;
  int external_clip_change_during_poll;
  int target_never_mutates;
  int caret_moves_before_content;
  int degrade_post_to_caret_only_until_180;
  int long_doc_caret_shift_until_180;
  int write_clip_fails;
  int clipboard_sensitive;
  int clipboard_has_internal_restore;
  UINT send_ctrl_v_return;
  int refocus_fails;
  DWORD clip_seq;
  DWORD owned_seq;
  int clip_writes;
  int clip_restores;
  int ctrl_v_sends;
  int refocus_calls;
  int pasted_into_id;
  char clip_text[128];
  char consumed_text[128];
  MockFillEl field_a;
  MockFillEl field_b;
  MockFillEl span_in_a;
  MockFillEl span_in_b;
  MockFillEl *focused;
  int saved_had_selection;
  PtWinEditableSnapshot saved_pick_snap;
};

static PtWinEditableSnapshot make_mock_snap(const char *val, int has_sel, const char *sel,
                                            int has_pos, long long s0, long long s1) {
  PtWinEditableSnapshot s;
  memset(&s, 0, sizeof(s));
  if (val) {
    s.has_value = 1;
    s.value_len = strlen(val);
    s.value_hash = pt_fnv1a_64(val, s.value_len);
  }
  if (has_sel) {
    const char *st = sel ? sel : "";
    s.has_sel_info = 1;
    s.sel_range_count = 1;
    s.sel_len = strlen(st);
    s.sel_empty = (s.sel_len == 0) ? 1 : 0;
    s.sel_hash = pt_fnv1a_64(st, s.sel_len);
    if (has_pos) {
      s.has_sel_pos = 1;
      s.sel_start = s0;
      s.sel_end = s1;
    }
  }
  s.readable = (s.has_value || s.has_doc_text || s.has_sel_info) ? 1 : 0;
  return s;
}

static ULONGLONG mf_now(void *v) { return ((MockFillCtx *)v)->now; }
static void mf_sleep(void *v, DWORD ms) {
  MockFillCtx *c = (MockFillCtx *)v;
  c->now += ms;
  if (c->ctrl_v_sends > 0 && c->cancel_after_ctrl_v && c->now >= 2020) {
    c->session_revoked = 1; // Cancel session 20ms after Ctrl+V!
  }
  if (c->ctrl_v_sends > 0 && c->caret_moves_before_content && c->now >= 2030 && c->now < 2180 && c->focused) {
    // Caret moves early at 30ms while value text is STILL unchanged!
    c->focused->snap = make_mock_snap("hello ", 1, "", 1, 2, 2);
  }
  if (c->ctrl_v_sends > 0 && c->degrade_post_to_caret_only_until_180 && c->now >= 2030 && c->now < 2180 && c->focused) {
    // Transient read failure drops value/doc_text while caret moved: MUST NOT trigger early restore!
    c->focused->snap = make_mock_snap(NULL, 1, "", 1, 2, 2);
  }
  if (c->ctrl_v_sends > 0 && c->long_doc_caret_shift_until_180 && c->now >= 2030 && c->now < 2180 && c->focused) {
    // 70000-char TextPattern-only doc: caret moves left by 1 char while doc head & Document-End tail stay unchanged!
    PtWinEditableSnapshot ls = make_mock_snap(NULL, 1, "", 1, 69999, 69999);
    ls.has_doc_text = 1;
    ls.doc_text_truncated = 1;
    ls.doc_text_len = 65536;
    ls.doc_text_hash = 0x1111ULL;
    ls.has_doc_tail = 1;
    ls.doc_tail_len = 256;
    ls.doc_tail_hash = 0xAAAAULL;
    ls.readable = 1;
    c->focused->snap = ls;
  }
  if (c->ctrl_v_sends > 0 && c->external_clip_change_during_poll && c->now >= 2060) {
    c->clip_seq += 5;
    snprintf(c->clip_text, sizeof(c->clip_text), "USER-NEW-COPY");
  }
  // Simulate async target paste 180ms after Ctrl+V (even after session cancellation or caret-only tick!).
  if (c->ctrl_v_sends > 0 && !c->target_never_mutates && c->pasted_into_id == 0 && c->now >= 2180) {
    MockFillEl *dst = c->focused;
    while (dst && pt_classify_win_focus_node(dst->props_ok, &dst->props) == PT_NODE_TRANSPARENT_CHILD && dst->parent) {
      dst = dst->parent;
    }
    snprintf(c->consumed_text, sizeof(c->consumed_text), "%s", c->clip_text);
    c->pasted_into_id = dst ? dst->id : 0;
    if (dst) {
      if (c->long_doc_caret_shift_until_180) {
        PtWinEditableSnapshot ls = make_mock_snap(NULL, 1, "", 1, 70008, 70008);
        ls.has_doc_text = 1;
        ls.doc_text_truncated = 1;
        ls.doc_text_len = 65536;
        ls.doc_text_hash = 0x1111ULL;
        ls.has_doc_tail = 1;
        ls.doc_tail_len = 256;
        ls.doc_tail_hash = 0xBBBBULL;
        ls.readable = 1;
        dst->snap = ls;
      } else {
        dst->snap = make_mock_snap("hello AI-REPLY", 1, "", 1, 14, 14);
      }
    }
  }
}
static int mf_locked(void *v) { return ((MockFillCtx *)v)->screen_locked; }
static const char *mf_abort(void *v, int gen) {
  MockFillCtx *c = (MockFillCtx *)v;
  if (c->screen_locked || c->session_revoked) return "locked";
  if (gen != c->current_gen) return "window_changed";
  return NULL;
}
static int mf_resolve(void *v, int pid, unsigned int wid, PtFillTargetInfo *out, const char **err) {
  MockFillCtx *c = (MockFillCtx *)v;
  if (c->missing_saved_target) { *err = "window_changed"; return 0; }
  if (c->is_pw_mgr) { *err = "protected_target"; return 0; }
  if (c->uipi_blocked) { *err = "paste_failed"; return 0; }
  memset(out, 0, sizeof(*out));
  out->has_saved = 1;
  out->hwnd = (HWND)(uintptr_t)wid;
  out->wid = wid;
  out->real_pid = (DWORD)pid;
  out->host_pid = (DWORD)pid;
  out->scale = 1.0;
  out->saved_rid = c->field_a.rid;
  out->had_selection = c->saved_had_selection;
  out->pick_snap = c->saved_pick_snap;
  return 1;
}
static int mf_recheck(void *v, const PtFillTargetInfo *, const char **err) {
  MockFillCtx *c = (MockFillCtx *)v;
  if (c->is_pw_mgr) { *err = "protected_target"; return 0; }
  if (c->uipi_blocked) { *err = "paste_failed"; return 0; }
  return 1;
}
static int mf_fg(void *v, const PtFillTargetInfo *) { return ((MockFillCtx *)v)->foreground; }
static int mf_handoff(void *v, const PtFillTargetInfo *, int, const char **err) {
  MockFillCtx *c = (MockFillCtx *)v;
  if (!c->foreground) c->foreground = 1;
  if (!c->foreground) { *err = "app_not_frontmost"; return 0; }
  return 1;
}
static int mf_ime(void *v, const PtFillTargetInfo *) {
  MockFillCtx *c = (MockFillCtx *)v;
  c->ime_calls++;
  return c->ime_active;
}
static int mf_mods(void *v) { return ((MockFillCtx *)v)->mods_clear; }
static DWORD mf_seq(void *v) { return ((MockFillCtx *)v)->clip_seq; }
static int mf_snap_clip(void *v, PtClipSnapshot *out, const char **err) {
  MockFillCtx *c = (MockFillCtx *)v;
  memset(out, 0, sizeof(*out));
  DWORD zero = 0;
  PtClipFmtClass cls = pt_classify_win_clip_format(
      0xC001, "ExcludeClipboardContentFromMonitorProcessing",
      c->clipboard_has_internal_restore, 0, (const uint8_t *)&zero, sizeof(zero));
  if (c->clipboard_sensitive && cls == PT_CLIP_FMT_SENSITIVE) {
    *err = "clipboard_sensitive";
    return 0;
  }
  out->initial_seq = c->clip_seq;
  out->count = 1;
  out->items = (PtClipFmtBlob *)calloc(1, sizeof(PtClipFmtBlob));
  out->items[0].fmt = CF_UNICODETEXT;
  out->items[0].len = strlen(c->clip_text) + 1;
  out->items[0].data = (uint8_t *)_strdup(c->clip_text);
  return 1;
}
static int mf_write_clip(void *v, const PtClipSnapshot *rollback_snap, const wchar_t *wtext, size_t wlen,
                         int *has_owned, DWORD *owned_seq, int *rolled_back, const char **err) {
  MockFillCtx *c = (MockFillCtx *)v;
  c->clip_writes++;
  *has_owned = 0;
  *owned_seq = 0;
  *rolled_back = 0;
  if (c->clip_seq != rollback_snap->initial_seq) { *err = "clipboard_changed"; return 0; }
  c->clip_seq += 4;
  if (c->write_clip_fails) {
    // In-lock rollback restores original clipboard cleanly before returning.
    if (rollback_snap && rollback_snap->count > 0 && rollback_snap->items[0].data) {
      snprintf(c->clip_text, sizeof(c->clip_text), "%s", (const char *)rollback_snap->items[0].data);
      *rolled_back = 1;
    }
    *err = "write_failed";
    return 0;
  }
  *has_owned = 1;
  *owned_seq = c->clip_seq;
  c->owned_seq = c->clip_seq;
  char *u = pt_wide_to_utf8_cap(wtext, (int)wlen, sizeof(c->clip_text) - 1);
  snprintf(c->clip_text, sizeof(c->clip_text), "%s", u ? u : "");
  free(u);
  return 1;
}
static int mf_restore_clip(void *v, const PtClipSnapshot *snap, DWORD owned_seq) {
  MockFillCtx *c = (MockFillCtx *)v;
  if (c->clip_seq != owned_seq) return 0;
  c->clip_restores++;
  c->clip_seq += 2;
  if (snap && snap->count > 0 && snap->items[0].data) {
    snprintf(c->clip_text, sizeof(c->clip_text), "%s", (const char *)snap->items[0].data);
  }
  c->clipboard_has_internal_restore = 1;
  return 1;
}
static MockFillEl *mf_resolve_chain(MockFillEl *start, void *ref_el, const PtRuntimeId *ref_rid) {
  PtFocusChainNode chain[8];
  MockFillEl *els[8];
  int n = 0;
  for (MockFillEl *cur = start; cur && n < 8; cur = cur->parent) {
    memset(&chain[n], 0, sizeof(chain[n]));
    chain[n].role = pt_classify_win_focus_node(cur->props_ok, &cur->props);
    chain[n].rid = cur->rid;
    chain[n].direct_ref_match = (ref_el && ref_el == cur) ? 1 : 0;
    els[n] = cur;
    n++;
  }
  int idx = pt_resolve_nearest_editable_in_chain(chain, n, ref_rid);
  return (idx >= 0) ? els[idx] : NULL;
}

static int mf_validate(void *v, const PtFillTargetInfo *, PtRect, void *ref_el,
                       const PtRuntimeId *ref_rid, int is_final_check, ULONGLONG,
                       void **out_el, PtRuntimeId *out_rid, const char **err) {
  MockFillCtx *c = (MockFillCtx *)v;
  c->focus_polls++;
  if (!is_final_check && c->focus_polls <= c->settle_polls_before_focus) {
    *err = "target_not_editable";
    return 0;
  }
  if (is_final_check && c->jump_to_b_on_final) {
    c->focused = &c->field_b;
  }
  MockFillEl *matched = mf_resolve_chain(c->focused, ref_el, ref_rid);
  if (!matched) {
    *err = is_final_check ? "window_changed" : "target_not_editable";
    return 0;
  }
  matched->refs++;
  *out_el = matched;
  *out_rid = matched->rid;
  return 1;
}
static int mf_confirm_fast(void *v, const PtFillTargetInfo *, void *expected_el,
                           const PtRuntimeId *expected_rid) {
  MockFillCtx *c = (MockFillCtx *)v;
  c->confirm_fast_calls++;
  if (c->ime_calls >= 2) c->ime_before_confirm_ok = 1;
  MockFillEl *matched = mf_resolve_chain(c->focused, expected_el, expected_rid);
  if (!matched) return 0;
  if (c->confirm_fast_lag_ms > 0) {
    c->now += c->confirm_fast_lag_ms;
  }
  if (c->jump_to_b_in_confirm_fast_after_match) {
    c->focused = &c->field_b;
  }
  if (c->switch_fg_in_confirm_fast) {
    c->foreground = 0;
  }
  return 1;
}
static int mf_refocus(void *v, const PtFillTargetInfo *, PtRect, int, ULONGLONG) {
  MockFillCtx *c = (MockFillCtx *)v;
  c->refocus_calls++;
  if (c->refocus_fails) return 0;
  c->focused = &c->field_a;
  if (c->auto_select_all_on_focus) {
    c->field_a.snap = make_mock_snap("existing", 1, "existing", 1, 0, 8);
  }
  return 1;
}
static PtWinEditableSnapshot mf_capture(void *v, void *el, int post_paste) {
  MockFillCtx *c = (MockFillCtx *)v;
  MockFillEl *me = (MockFillEl *)el;
  if (!post_paste) {
    c->capture_calls++;
    if (c->collapse_sel_before_paste && c->clip_writes > 0) {
      me->snap = make_mock_snap("hello world", 1, "", 1, 2, 2);
    }
    // P1-1 regression hook: simulate foreground switch or A->B focus jump DURING the second capture_snapshot!
    if (c->capture_calls == 2) {
      if (c->switch_fg_in_second_capture) c->foreground = 0;
      if (c->jump_to_b_in_second_capture) c->focused = &c->field_b;
    }
  }
  return me->snap;
}
static void mf_release(void *, void *el) {
  if (el) ((MockFillEl *)el)->refs--;
}
static UINT mf_send_ctrl_v(void *v) {
  MockFillCtx *c = (MockFillCtx *)v;
  c->ctrl_v_sends++;
  c->now = 2000;
  return c->send_ctrl_v_return;
}

static PtWinEditableProps make_writable_doc_props(void) {
  PtWinEditableProps p;
  memset(&p, 0, sizeof(p));
  p.ct = UIA_DocumentControlTypeId;
  p.is_enabled = 1;
  p.is_focusable = 1;
  p.has_text_pattern = 1;
  p.has_text_edit = 1;
  return p;
}

static PtWinEditableProps make_writable_edit_props(void) {
  PtWinEditableProps p;
  memset(&p, 0, sizeof(p));
  p.ct = UIA_EditControlTypeId;
  p.is_enabled = 1;
  p.is_focusable = 1;
  p.has_value_pattern = 1;
  p.value_read_only = 0;
  return p;
}

static PtWinEditableProps make_static_span_props(void) {
  PtWinEditableProps p;
  memset(&p, 0, sizeof(p));
  p.ct = UIA_TextControlTypeId;
  p.is_enabled = 1;
  return p;
}

static void init_mock_fill_ctx(MockFillCtx *c) {
  memset(c, 0, sizeof(*c));
  c->now = 1000;
  c->current_gen = 50;
  c->foreground = 1;
  c->mods_clear = 1;
  c->send_ctrl_v_return = 4;
  c->clip_seq = 10;
  snprintf(c->clip_text, sizeof(c->clip_text), "USER-OLD-CLIPBOARD");
  c->field_a.id = 1;
  c->field_a.props_ok = 1;
  c->field_a.props = make_writable_doc_props();
  c->field_a.rid.len = 2;
  c->field_a.rid.ids[0] = 42;
  c->field_a.rid.ids[1] = 101;
  c->field_a.snap = make_mock_snap("hello ", 1, "", 1, 6, 6);
  c->field_b.id = 2;
  c->field_b.props_ok = 1;
  c->field_b.props = make_writable_edit_props();
  c->field_b.rid.len = 2;
  c->field_b.rid.ids[0] = 42;
  c->field_b.rid.ids[1] = 202;
  c->field_b.snap = make_mock_snap("other", 1, "", 1, 5, 5);
  c->span_in_a.id = 3;
  c->span_in_a.props_ok = 1;
  c->span_in_a.props = make_static_span_props();
  c->span_in_a.parent = &c->field_a;
  c->span_in_a.rid.len = 2;
  c->span_in_a.rid.ids[0] = 42;
  c->span_in_a.rid.ids[1] = 303;
  c->span_in_b.id = 4;
  c->span_in_b.props_ok = 1;
  c->span_in_b.props = make_static_span_props();
  c->span_in_b.parent = &c->field_b;
  c->span_in_b.rid.len = 2;
  c->span_in_b.rid.ids[0] = 42;
  c->span_in_b.rid.ids[1] = 404;
  c->focused = &c->field_a;
  c->saved_had_selection = 0;
  c->saved_pick_snap = c->field_a.snap;
}

static PtFillOps make_mock_fill_ops(MockFillCtx *c) {
  PtFillOps ops = {
      c, mf_now, mf_sleep, mf_locked, mf_abort, mf_resolve, mf_recheck, mf_fg, mf_handoff,
      mf_ime, mf_mods, mf_snap_clip, mf_seq, mf_write_clip, mf_restore_clip, mf_validate,
      mf_confirm_fast, mf_refocus, mf_capture, mf_release, mf_send_ctrl_v,
  };
  return ops;
}

static void test_fill_back_predicates_clipboard_and_end_to_end(void) {
  // 0. Real Win32 clipboard snapshot/write/restore engine tests (P1-4, P1-5, P1-6).
  test_real_win32_clipboard_engine();

  // 1. Editable target predicate matrix (explicit writability required; read-only TextPattern Edit rejected!).
  PtWinEditableProps ep;
  memset(&ep, 0, sizeof(ep));
  ep.ct = UIA_EditControlTypeId;
  ep.is_enabled = 1;
  ep.has_value_pattern = 1;
  ep.value_read_only = 0;
  assert(pt_is_win_editable_target(&ep) == 1);
  // Read-only ValuePattern overrides TextPattern/TextEditPattern!
  ep.value_read_only = 1;
  ep.has_text_pattern = 1;
  ep.has_text_edit = 1;
  ep.is_focusable = 1;
  assert(pt_is_win_editable_target(&ep) == 0);
  // P2-1: Edit with ONLY TextPattern + focusable (no ValuePattern, no TextEditPattern) is NOT provably writable!
  memset(&ep, 0, sizeof(ep));
  ep.ct = UIA_EditControlTypeId;
  ep.is_enabled = 1;
  ep.is_focusable = 1;
  ep.has_text_pattern = 1;
  assert(pt_is_win_editable_target(&ep) == 0);
  ep.has_text_edit = 1;
  assert(pt_is_win_editable_target(&ep) == 1);
  // Contenteditable Document with TextEditPattern + focusable is editable; read-only webpage is NOT.
  memset(&ep, 0, sizeof(ep));
  ep.ct = UIA_DocumentControlTypeId;
  ep.is_enabled = 1;
  ep.is_focusable = 1;
  ep.has_text_edit = 1;
  assert(pt_is_win_editable_target(&ep) == 1);
  ep.has_text_edit = 0;
  ep.has_text_pattern = 1;
  assert(pt_is_win_editable_target(&ep) == 0);
  // LegacyIAccessible STATE_SYSTEM_READONLY or PROTECTED blocks editing.
  memset(&ep, 0, sizeof(ep));
  ep.ct = UIA_EditControlTypeId;
  ep.is_enabled = 1;
  ep.has_value_pattern = 1;
  ep.value_read_only = 0;
  ep.has_legacy_state = 1;
  ep.legacy_state = STATE_SYSTEM_READONLY;
  assert(pt_is_win_editable_target(&ep) == 0);
  ep.legacy_state = STATE_SYSTEM_PROTECTED;
  assert(pt_is_win_editable_target(&ep) == 0);
  ep.legacy_state = 0;
  ep.is_enabled = 0;
  assert(pt_is_win_editable_target(&ep) == 0);
  ep.is_enabled = 1;
  ep.is_password_manager = 1;
  assert(pt_is_win_editable_target(&ep) == 0);
  ep.is_password_manager = 0;
  ep.window_only = 1;
  assert(pt_is_win_editable_target(&ep) == 0);
  // ComboBox: writable ValuePattern OK, dropdown-only rejected.
  memset(&ep, 0, sizeof(ep));
  ep.ct = UIA_ComboBoxControlTypeId;
  ep.is_enabled = 1;
  ep.has_text_pattern = 1;
  ep.is_focusable = 1;
  assert(pt_is_win_editable_target(&ep) == 0);
  ep.has_value_pattern = 1;
  ep.value_read_only = 0;
  assert(pt_is_win_editable_target(&ep) == 1);

  // 2. UIPI, IME, strict RuntimeId identity (P1-2), and partial SendInput classifier (P1-7).
  assert(pt_uipi_blocks_input(0x2000, 0, 1, 0x2000, 0) == 0);
  assert(pt_uipi_blocks_input(0x2000, 0, 1, 0x1000, 0) == 0);
  assert(pt_uipi_blocks_input(0x2000, 0, 1, 0x3000, 0) == 1);
  assert(pt_uipi_blocks_input(0x2000, 0, 0, 0x2000, 0) == 1);
  assert(pt_uipi_blocks_input(0x2000, 0, 1, 0x2000, 1) == 1);
  assert(pt_uipi_blocks_input(0x2000, 1, 1, 0x3000, 0) == 0);
  assert(pt_is_ime_candidate_class(L"Microsoft.IME.UIManager.CandidateWindow.Host") == 1);
  assert(pt_is_ime_candidate_class(L"MSIME_Candidate") == 1);
  assert(pt_is_ime_candidate_class(L"OimeDirectUIWindow") == 0);
  assert(pt_is_ime_candidate_class(L"Chrome_WidgetWin_1") == 0);

  PtRuntimeId rid_a = {2, {42, 101}};
  PtRuntimeId rid_b = {2, {42, 202}};
  PtRuntimeId rid_c = {2, {42, 303}};
  PtRuntimeId rid_empty = {0, {0}};
  // P1-2 (Round 4 3-state boundary): derive chain roles from real PtWinEditableProps via pt_classify_win_focus_node!
  {
    PtWinEditableProps doc_a = make_writable_doc_props();
    PtWinEditableProps edit_b_writable = make_writable_edit_props();
    PtWinEditableProps span_static = make_static_span_props();
    PtWinEditableProps edit_b_text_only;
    memset(&edit_b_text_only, 0, sizeof(edit_b_text_only));
    edit_b_text_only.ct = UIA_EditControlTypeId;
    edit_b_text_only.is_enabled = 1;
    edit_b_text_only.is_focusable = 1;
    edit_b_text_only.has_text_pattern = 1; // Not provably writable -> MUST be OPAQUE_BOUNDARY!
    PtWinEditableProps edit_b_ro_failed;
    memset(&edit_b_ro_failed, 0, sizeof(edit_b_ro_failed));
    edit_b_ro_failed.ct = UIA_EditControlTypeId;
    edit_b_ro_failed.is_enabled = 1;
    edit_b_ro_failed.is_focusable = 1;
    edit_b_ro_failed.has_value_pattern = 1;
    edit_b_ro_failed.value_read_only = 1;
    edit_b_ro_failed.props_incomplete = 1; // IsReadOnly read failed -> MUST be OPAQUE_BOUNDARY!

    assert(pt_classify_win_focus_node(1, &doc_a) == PT_NODE_EDITABLE_TARGET);
    assert(pt_classify_win_focus_node(1, &edit_b_writable) == PT_NODE_EDITABLE_TARGET);
    assert(pt_classify_win_focus_node(1, &span_static) == PT_NODE_TRANSPARENT_CHILD);
    assert(pt_classify_win_focus_node(1, &edit_b_text_only) == PT_NODE_OPAQUE_BOUNDARY);
    assert(pt_classify_win_focus_node(1, &edit_b_ro_failed) == PT_NODE_OPAQUE_BOUNDARY);
    assert(pt_classify_win_focus_node(0, &span_static) == PT_NODE_OPAQUE_BOUNDARY);
    // Same-RID TextEdit control whose ValuePattern availability read failed (has_value_pattern=0, props_incomplete=1):
    // MUST return OPAQUE_BOUNDARY (never EDITABLE_TARGET) even though value_read_only==0!
    PtWinEditableProps text_edit_val_unknown = doc_a;
    text_edit_val_unknown.props_incomplete = 1;
    assert(pt_is_win_editable_target(&text_edit_val_unknown) == 0);
    assert(pt_classify_win_focus_node(1, &text_edit_val_unknown) == PT_NODE_OPAQUE_BOUNDARY);
    // Legacy-protected static Span MUST return OPAQUE_BOUNDARY (never TRANSPARENT_CHILD climbing to Document A)!
    PtWinEditableProps span_legacy_prot = span_static;
    span_legacy_prot.has_legacy_state = 1;
    span_legacy_prot.legacy_state = STATE_SYSTEM_PROTECTED;
    assert(pt_classify_win_focus_node(1, &span_legacy_prot) == PT_NODE_OPAQUE_BOUNDARY);
    PtFocusChainNode prot_span_in_a[2] = {
        {pt_classify_win_focus_node(1, &span_legacy_prot), rid_c, 0},
        {pt_classify_win_focus_node(1, &doc_a), rid_a, 1},
    };
    assert(pt_resolve_nearest_editable_in_chain(prot_span_in_a, 2, &rid_a) == -1);

    PtFocusChainNode direct_a[1] = {{pt_classify_win_focus_node(1, &doc_a), rid_a, 0}};
    assert(pt_resolve_nearest_editable_in_chain(direct_a, 1, &rid_a) == 0);
    assert(pt_resolve_nearest_editable_in_chain(direct_a, 1, &rid_empty) == -1);
    PtFocusChainNode sibling_b[1] = {{pt_classify_win_focus_node(1, &edit_b_writable), rid_b, 0}};
    assert(pt_resolve_nearest_editable_in_chain(sibling_b, 1, &rid_a) == -1);
    // Negative: writable Edit B nested inside Document A -> REJECTED!
    PtFocusChainNode nested_b_in_a[2] = {
        {pt_classify_win_focus_node(1, &edit_b_writable), rid_b, 0},
        {pt_classify_win_focus_node(1, &doc_a), rid_a, 1},
    };
    assert(pt_resolve_nearest_editable_in_chain(nested_b_in_a, 2, &rid_a) == -1);
    // Negative: unproven TextPattern-only Edit B nested inside Document A -> OPAQUE_BOUNDARY stops climb!
    PtFocusChainNode text_only_b_in_a[2] = {
        {pt_classify_win_focus_node(1, &edit_b_text_only), rid_b, 0},
        {pt_classify_win_focus_node(1, &doc_a), rid_a, 1},
    };
    assert(pt_resolve_nearest_editable_in_chain(text_only_b_in_a, 2, &rid_a) == -1);
    // Negative: IsReadOnly-failed Edit B nested inside Document A -> OPAQUE_BOUNDARY stops climb!
    PtFocusChainNode ro_failed_b_in_a[2] = {
        {pt_classify_win_focus_node(1, &edit_b_ro_failed), rid_b, 0},
        {pt_classify_win_focus_node(1, &doc_a), rid_a, 1},
    };
    assert(pt_resolve_nearest_editable_in_chain(ro_failed_b_in_a, 2, &rid_a) == -1);
    // Negative: static Span inside unproven Edit B inside Document A -> REJECTED!
    PtFocusChainNode span_in_unproven_b[3] = {
        {pt_classify_win_focus_node(1, &span_static), rid_c, 0},
        {pt_classify_win_focus_node(1, &edit_b_text_only), rid_b, 0},
        {pt_classify_win_focus_node(1, &doc_a), rid_a, 1},
    };
    assert(pt_resolve_nearest_editable_in_chain(span_in_unproven_b, 3, &rid_a) == -1);
    // Positive: static Span directly inside Document A -> attributes upward to A!
    PtFocusChainNode span_in_a_chain[2] = {
        {pt_classify_win_focus_node(1, &span_static), rid_c, 0},
        {pt_classify_win_focus_node(1, &doc_a), rid_a, 0},
    };
    assert(pt_resolve_nearest_editable_in_chain(span_in_a_chain, 2, &rid_a) == 1);
  }

  // P1-3 + P2-4: Connected conversion -> pick decision -> 16 KiB JSON encoding (long ASCII, CJK, NUL, surrogate, control-char expansion).
  {
    auto run_pick_encode = [](const wchar_t *sel_w, int sel_wlen, const char *title_s,
                              const char *win_title_s, int *out_ed, int *out_hs,
                              int *out_sel_kept, long long *out_json_len) -> char * {
      int lossless = 0;
      char *sel_u = pt_wide_to_utf8_checked(sel_w, sel_wlen, 2048, &lossless);
      PtWinEditableSnapshot snap;
      memset(&snap, 0, sizeof(snap));
      snap.readable = 1;
      snap.has_sel_info = 1;
      snap.sel_range_count = 1;
      snap.sel_empty = (sel_wlen == 0) ? 1 : 0;
      snap.sel_len = (size_t)sel_wlen;
      snap.sel_hash = pt_fnv1a_64(sel_w, (size_t)sel_wlen * sizeof(wchar_t));
      snap.has_sel_pos = 1;
      snap.sel_start = 0;
      snap.sel_end = sel_wlen;
      if (sel_wlen >= 8192 || (sel_wlen > 0 && !lossless)) snap.sel_truncated = 1;
      char *ed_sel = (lossless && sel_wlen > 0) ? _strdup(sel_u) : NULL;
      PtPickPayload pay;
      memset(&pay, 0, sizeof(pay));
      pay.bundle_id = _strdup("win.notepad");
      pay.app_name = _strdup("Notepad");
      pay.window_title = _strdup(win_title_s ? win_title_s : "Doc");
      pay.bounds = PtRect{10, 10, 300, 120};
      pay.target_role = _strdup("AXTextArea");
      pay.has_role = 1;
      if (title_s) {
        pay.target_title = _strdup(title_s);
        pay.has_title = 1;
      }
      if (sel_u && *sel_u) {
        pay.target_selected = sel_u;
        pay.has_selected = 1;
      } else {
        free(sel_u);
      }
      int pe = 0, ph = 0;
      pt_apply_editable_pick_decision(&snap, &ed_sel, &pay.target_selected, &pay.has_selected, &pe, &ph);
      free(ed_sel);
      long long jlen = 0;
      char *j = pt_encode_pick_limited_checked(&pay, &pe, &ph, NULL, &jlen);
      if (out_ed) *out_ed = pe;
      if (out_hs) *out_hs = ph;
      if (out_sel_kept) *out_sel_kept = (pay.has_selected && pay.target_selected && *pay.target_selected) ? 1 : 0;
      if (out_json_len) *out_json_len = jlen;
      pt_pick_payload_free(&pay);
      return j;
    };

    // 5000 ASCII chars -> lossless==0 -> replace disabled while preview text is preserved!
    wchar_t ascii5000[5001];
    for (int i = 0; i < 5000; ++i) ascii5000[i] = L'a';
    ascii5000[5000] = L'\0';
    int pe = -1, ph = -1, kept = -1;
    long long jlen = 0;
    char *j = run_pick_encode(ascii5000, 5000, "Title", "Win", &pe, &ph, &kept, &jlen);
    assert(j && pe == 0 && ph == 0 && kept == 1 && strstr(j, "\"editable\":false"));
    free(j);

    // 700 CJK chars (2100 UTF-8 bytes > 2048) -> disabled; 682 CJK chars (2046 UTF-8 bytes) -> enabled!
    wchar_t cjk700[701];
    for (int i = 0; i < 700; ++i) cjk700[i] = (wchar_t)0x4E2D;
    cjk700[700] = L'\0';
    j = run_pick_encode(cjk700, 700, "Title", "Win", &pe, &ph, &kept, &jlen);
    assert(j && pe == 0 && ph == 0 && kept == 1);
    free(j);
    j = run_pick_encode(cjk700, 682, "Title", "Win", &pe, &ph, &kept, &jlen);
    assert(j && pe == 1 && ph == 1 && kept == 1 && strstr(j, "\"editable\":true"));
    free(j);

    // Embedded NUL & unpaired UTF-16 surrogate 0xD800 -> lossless==0 -> replace disabled!
    wchar_t with_nul[5] = {L'a', L'b', L'\0', L'c', L'd'};
    j = run_pick_encode(with_nul, 5, "Title", "Win", &pe, &ph, &kept, &jlen);
    assert(j && pe == 0 && ph == 0 && kept == 1);
    free(j);
    wchar_t unpaired_sur[3] = {L'a', (wchar_t)0xD800, L'b'};
    int sur_lossless = 1;
    char *u_sur = pt_wide_to_utf8_checked(unpaired_sur, 3, 2048, &sur_lossless);
    assert(u_sur && sur_lossless == 0);
    free(u_sur);
    j = run_pick_encode(unpaired_sur, 3, "Title", "Win", &pe, &ph, &kept, &jlen);
    assert(j && pe == 0 && ph == 0);
    free(j);

    // P2-4 Case A: 2048 U+0001 selection (12288 escaped) + 1024 U+0001 target_title (6144 escaped > 16384):
    // target_title trims FIRST so 2048-byte selection stays intact and replace remains valid!
    wchar_t ctrl2048[2049];
    for (int i = 0; i < 2048; ++i) ctrl2048[i] = (wchar_t)0x0001;
    ctrl2048[2048] = L'\0';
    char ctrl_title[1025];
    memset(ctrl_title, 0x01, 1024);
    ctrl_title[1024] = '\0';
    j = run_pick_encode(ctrl2048, 2048, ctrl_title, "Win", &pe, &ph, &kept, &jlen);
    assert(j && jlen <= 16384 && pe == 1 && ph == 1 && strstr(j, "\"editable\":true"));
    free(j);

    // P2-4 Case B: 2048 U+0001 selection + huge window_title forces selected_text trim under 16 KiB -> MUST disable replace!
    char big_win[5001];
    memset(big_win, 'W', 5000);
    big_win[5000] = '\0';
    j = run_pick_encode(ctrl2048, 2048, ctrl_title, big_win, &pe, &ph, &kept, &jlen);
    assert(j && jlen <= 16384 && pe == 0 && ph == 0 && strstr(j, "\"editable\":false") && strstr(j, "\"has_selection\":false"));
    free(j);

    // Stale leaf/block selected_text MUST be cleared when editable pick settles on insert mode (has_selection=false)!
    PtWinEditableSnapshot empty_ins = make_mock_snap("hello", 1, "", 1, 5, 5);
    char *stale_sel = _strdup("stale-leaf-selection");
    char *no_ed_sel = NULL;
    int hs2 = 1, pe2 = -1, ph2 = -1;
    pt_apply_editable_pick_decision(&empty_ins, &no_ed_sel, &stale_sel, &hs2, &pe2, &ph2);
    assert(pe2 == 1 && ph2 == 0 && stale_sel == NULL && hs2 == 0);
  }

  int nv = -1, nc = -1, mc = -1;
  pt_eval_send_ctrl_v_result(0, &nv, &nc, &mc); assert(nv == 0 && nc == 0 && mc == 0);
  pt_eval_send_ctrl_v_result(1, &nv, &nc, &mc); assert(nv == 0 && nc == 1 && mc == 0);
  pt_eval_send_ctrl_v_result(2, &nv, &nc, &mc); assert(nv == 1 && nc == 1 && mc == 1);
  pt_eval_send_ctrl_v_result(3, &nv, &nc, &mc); assert(nv == 0 && nc == 1 && mc == 1);
  pt_eval_send_ctrl_v_result(4, &nv, &nc, &mc); assert(nv == 0 && nc == 0 && mc == 1);

  // 3. Clipboard format classifier.
  DWORD dw0 = 0, dw1 = 1;
  assert(pt_classify_win_clip_format(0xC001, PT_INTERNAL_CLIPBOARD_RESTORE_TYPE, 1, 0, NULL, 0) == PT_CLIP_FMT_SKIP);
  assert(pt_classify_win_clip_format(0xC002, "ExcludeClipboardContentFromMonitorProcessing", 0, 0, NULL, 0) == PT_CLIP_FMT_SENSITIVE);
  assert(pt_classify_win_clip_format(0xC002, "ExcludeClipboardContentFromMonitorProcessing", 1, 0, NULL, 0) == PT_CLIP_FMT_SKIP);
  assert(pt_classify_win_clip_format(0xC003, "CanIncludeInClipboardHistory", 0, 0, (const uint8_t *)&dw0, 4) == PT_CLIP_FMT_SENSITIVE);
  assert(pt_classify_win_clip_format(0xC003, "CanIncludeInClipboardHistory", 0, 0, (const uint8_t *)&dw1, 4) == PT_CLIP_FMT_COPY);
  assert(pt_classify_win_clip_format(0xC003, "CanIncludeInClipboardHistory", 1, 0, (const uint8_t *)&dw0, 4) == PT_CLIP_FMT_SKIP);
  assert(pt_classify_win_clip_format(0xC004, "CanUploadClipboardToCloudClipboard", 0, 0, (const uint8_t *)&dw0, 4) == PT_CLIP_FMT_SENSITIVE);
  assert(pt_classify_win_clip_format(0xC005, "Clipboard Viewer Ignore", 1, 0, NULL, 0) == PT_CLIP_FMT_SENSITIVE);
  assert(pt_classify_win_clip_format(0xC006, "com.agilebits.onepassword", 1, 0, NULL, 0) == PT_CLIP_FMT_SENSITIVE);
  assert(pt_classify_win_clip_format(CF_BITMAP, "", 0, 1, NULL, 0) == PT_CLIP_FMT_SKIP);
  assert(pt_classify_win_clip_format(CF_BITMAP, "", 0, 0, NULL, 0) == PT_CLIP_FMT_UNSUPPORTED);
  assert(pt_classify_win_clip_format(CF_ENHMETAFILE, "", 0, 1, NULL, 0) == PT_CLIP_FMT_UNSUPPORTED);
  assert(pt_classify_win_clip_format(CF_UNICODETEXT, "", 0, 0, NULL, 0) == PT_CLIP_FMT_COPY);
  assert(pt_can_restore_clipboard_seq(1, 42, 42) == 1);
  assert(pt_can_restore_clipboard_seq(1, 42, 43) == 0);
  assert(pt_can_restore_clipboard_seq(0, 42, 42) == 0);

  // 4. Selection safety (P1-3) & content-first mutation detection (P2-3).
  PtWinEditableSnapshot ins_exp = make_mock_snap("hello", 1, "", 1, 5, 5);
  PtWinEditableSnapshot ins_ok = make_mock_snap("hello", 1, "", 1, 5, 5);
  PtWinEditableSnapshot ins_auto_sel = make_mock_snap("hello", 1, "hello", 1, 0, 5);
  assert(pt_refocused_selection_safe_win(0, &ins_exp, &ins_ok) == 1);
  assert(pt_refocused_selection_safe_win(0, &ins_exp, &ins_auto_sel) == 0);
  // Value-only non-empty field MUST be rejected for insert (cannot detect Win32 auto-select-all); empty Value-only OK!
  PtWinEditableSnapshot val_nonempty = make_mock_snap("existing", 0, NULL, 0, 0, 0);
  PtWinEditableSnapshot val_empty = make_mock_snap("", 0, NULL, 0, 0, 0);
  assert(pt_refocused_selection_safe_win(0, &val_nonempty, &val_nonempty) == 0);
  assert(pt_refocused_selection_safe_win(0, &val_empty, &val_empty) == 1);
  // Replace requires unique, non-truncated, position-verified selection on BOTH sides!
  PtWinEditableSnapshot rep_exp = make_mock_snap("hello world", 1, "world", 1, 6, 11);
  PtWinEditableSnapshot rep_same = make_mock_snap("hello world", 1, "world", 1, 6, 11);
  PtWinEditableSnapshot rep_collapsed = make_mock_snap("hello world", 1, "", 1, 6, 6);
  PtWinEditableSnapshot rep_shifted = make_mock_snap("hello world", 1, "world", 1, 0, 5);
  PtWinEditableSnapshot rep_no_pos = make_mock_snap("hello world", 1, "world", 0, 0, 0);
  PtWinEditableSnapshot rep_trunc = rep_same;
  rep_trunc.sel_truncated = 1;
  PtWinEditableSnapshot rep_multi = rep_same;
  rep_multi.sel_range_count = 2;
  assert(pt_refocused_selection_safe_win(1, &rep_exp, &rep_same) == 1);
  assert(pt_refocused_selection_safe_win(1, &rep_exp, &rep_collapsed) == 0);
  assert(pt_refocused_selection_safe_win(1, &rep_exp, &rep_shifted) == 0);
  assert(pt_refocused_selection_safe_win(1, &rep_no_pos, &rep_no_pos) == 0);
  assert(pt_refocused_selection_safe_win(1, &rep_exp, &rep_trunc) == 0);
  assert(pt_refocused_selection_safe_win(1, &rep_exp, &rep_multi) == 0);
  // P2-3 + Round 3/4: Caret-only move, Value->Legacy source change, or transient drop MUST NOT count as paste mutation!
  PtWinEditableSnapshot caret_only = make_mock_snap("hello", 1, "", 1, 2, 2);
  PtWinEditableSnapshot degraded_caret_only = make_mock_snap(NULL, 1, "", 1, 2, 2);
  PtWinEditableSnapshot degraded_to_legacy = make_mock_snap(NULL, 1, "", 1, 2, 2);
  degraded_to_legacy.has_legacy_value = 1;
  degraded_to_legacy.legacy_value_len = 9;
  degraded_to_legacy.legacy_value_hash = pt_fnv1a_64("different", 9);
  PtWinEditableSnapshot after_mut = make_mock_snap("hello AI", 1, "", 1, 8, 8);
  assert(pt_did_paste_mutate_target_win(&ins_ok, &ins_ok) == 0);
  assert(pt_did_paste_mutate_target_win(&ins_ok, &caret_only) == 0);
  assert(pt_did_paste_mutate_target_win(&ins_ok, &degraded_caret_only) == 0);
  assert(pt_did_paste_mutate_target_win(&ins_ok, &degraded_to_legacy) == 0);
  assert(pt_did_paste_mutate_target_win(&ins_ok, &after_mut) == 1);

  // Long TextPattern-only doc (>=65536 chars): Document-End anchored doc_tail ignores caret moves and detects real tail paste!
  PtWinEditableSnapshot long_doc_before = make_mock_snap(NULL, 1, "", 1, 70000, 70000);
  long_doc_before.has_doc_text = 1;
  long_doc_before.doc_text_truncated = 1;
  long_doc_before.doc_text_len = 65536;
  long_doc_before.doc_text_hash = 0x1111ULL;
  long_doc_before.has_doc_tail = 1;
  long_doc_before.doc_tail_len = 256;
  long_doc_before.doc_tail_hash = 0xAAAAULL;
  PtWinEditableSnapshot long_doc_caret_left = long_doc_before;
  long_doc_caret_left.sel_start = 69999;
  long_doc_caret_left.sel_end = 69999;
  PtWinEditableSnapshot long_doc_after = long_doc_before;
  long_doc_after.doc_tail_hash = 0xBBBBULL;
  assert(pt_did_paste_mutate_target_win(&long_doc_before, &long_doc_before) == 0);
  assert(pt_did_paste_mutate_target_win(&long_doc_before, &long_doc_caret_left) == 0);
  assert(pt_did_paste_mutate_target_win(&long_doc_before, &long_doc_after) == 1);

  // 5. Saved fill target lifecycle: begin_session clears pre-populated target; drop_preview preserves; read_region/end clear.
  PtFillTargetInfo ft;
  memset(&ft, 0, sizeof(ft));
  ft.has_saved = 1;
  ft.wid = 1234;
  ft.real_pid = 88;
  AcquireSRWLockExclusive(&pt_fill_lock);
  pt_fill_target = ft;
  ReleaseSRWLockExclusive(&pt_fill_lock);
  comma_point_begin_session();
  assert(pt_fill_target.has_saved == 0);
  AcquireSRWLockExclusive(&pt_fill_lock);
  pt_fill_target = ft;
  ReleaseSRWLockExclusive(&pt_fill_lock);
  comma_point_drop_preview();
  assert(pt_fill_target.has_saved == 1 && pt_fill_target.wid == 1234);
  long long rlen_tmp = 0;
  char *r_clear = comma_point_read_region(7, 0, 10, 10, 4, 4, &rlen_tmp);
  comma_point_free(r_clear);
  assert(pt_fill_target.has_saved == 0);
  AcquireSRWLockExclusive(&pt_fill_lock);
  pt_fill_target = ft;
  ReleaseSRWLockExclusive(&pt_fill_lock);
  comma_point_end_session();
  assert(pt_fill_target.has_saved == 0);

  // 6. Full end-to-end pt_fill_back_core_ops matrix (ZERO real desktop/clipboard/SendInput side effects!).
  const char *reply = "AI-REPLY";
  long long out_len = 0;

  // Case 1 + 10: Settle poll converges -> pastes AI-REPLY -> restores; second fill-back succeeds!
  {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.settle_polls_before_focus = 2;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":true") && strstr(j, "\"clipboard_restored\":true"));
    assert(c.ctrl_v_sends == 1 && c.pasted_into_id == 1 && strcmp(c.consumed_text, "AI-REPLY") == 0);
    assert(strcmp(c.clip_text, "USER-OLD-CLIPBOARD") == 0 && c.field_a.refs == 0 && c.field_b.refs == 0);
    free(j);
    c.now = 1000;
    c.pasted_into_id = 0;
    c.ctrl_v_sends = 0;
    c.capture_calls = 0;
    c.settle_polls_before_focus = 0;
    c.clipboard_sensitive = 1;
    c.field_a.snap = make_mock_snap("second ", 1, "", 1, 7, 7);
    c.saved_pick_snap = c.field_a.snap;
    char *j2 = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j2 && strstr(j2, "\"ok\":true") && strstr(j2, "\"clipboard_restored\":true"));
    assert(strcmp(c.clip_text, "USER-OLD-CLIPBOARD") == 0 && c.field_a.refs == 0);
    free(j2);
  }

  // P1-1: Foreground switches DURING second capture_snapshot -> 0 Ctrl+V, clipboard restored!
  {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.switch_fg_in_second_capture = 1;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":false") && strstr(j, "\"app_not_frontmost\"") && strstr(j, "\"clipboard_restored\":true"));
    assert(c.ctrl_v_sends == 0 && strcmp(c.clip_text, "USER-OLD-CLIPBOARD") == 0 && c.field_a.refs == 0);
    free(j);
  }
  // P1-1: Focus jumps A->B DURING second capture_snapshot -> confirm_focused_fast catches it -> 0 Ctrl+V, clipboard restored!
  {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.jump_to_b_in_second_capture = 1;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":false") && strstr(j, "\"window_changed\"") && strstr(j, "\"clipboard_restored\":true"));
    assert(c.ctrl_v_sends == 0 && strcmp(c.clip_text, "USER-OLD-CLIPBOARD") == 0 && c.field_a.refs == 0 && c.field_b.refs == 0);
    free(j);
  }
  // P1-1 Round 2: Foreground drops DURING confirm_focused_fast (which still returned 1) AND IME runs BEFORE confirm_fast!
  {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.switch_fg_in_confirm_fast = 1;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":false") && strstr(j, "\"app_not_frontmost\"") && strstr(j, "\"clipboard_restored\":true"));
    assert(c.ime_before_confirm_ok == 1 && c.confirm_fast_calls == 1);
    assert(c.ctrl_v_sends == 0 && strcmp(c.clip_text, "USER-OLD-CLIPBOARD") == 0 && c.field_a.refs == 0);
    free(j);
  }

  // P1-1 Round 4: confirm_focused_fast stalls 51 ms while intra-window focus switches A->B (foreground stays 1!) and returns 1 -> REJECTED!
  {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.confirm_fast_lag_ms = 51;
    c.jump_to_b_in_confirm_fast_after_match = 1;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":false") && strstr(j, "\"window_changed\"") && strstr(j, "\"clipboard_restored\":true"));
    assert(c.ctrl_v_sends == 0 && strcmp(c.clip_text, "USER-OLD-CLIPBOARD") == 0 && c.field_a.refs == 0 && c.field_b.refs == 0);
    free(j);
  }

  // P1-2 Round 4: Nested Edit B (writable, TextPattern-only, OR IsReadOnly-failed) inside Document A -> ALL REJECTED (0 Ctrl+V)!
  // Also Span -> unproven Edit B -> Document A -> REJECTED; while static Span -> Document A -> SUCCEEDS!
  {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.field_b.parent = &c.field_a;
    c.focused = &c.field_b;
    c.refocus_fails = 1;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":false") && strstr(j, "\"target_not_editable\"") && c.ctrl_v_sends == 0 && c.clip_writes == 0);
    free(j);
  }
  {
    // Unproven TextPattern-only Edit B inside Document A (and static Span inside B): MUST stop at OPAQUE_BOUNDARY!
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    memset(&c.field_b.props, 0, sizeof(c.field_b.props));
    c.field_b.props.ct = UIA_EditControlTypeId;
    c.field_b.props.is_enabled = 1;
    c.field_b.props.is_focusable = 1;
    c.field_b.props.has_text_pattern = 1;
    c.field_b.parent = &c.field_a;
    c.focused = &c.field_b;
    c.refocus_fails = 1;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":false") && strstr(j, "\"target_not_editable\"") && c.ctrl_v_sends == 0 && c.clip_writes == 0);
    free(j);
    // Static Span inside unproven Edit B inside Document A -> STILL blocked!
    c.focused = &c.span_in_b;
    c.focus_polls = 0;
    char *j2 = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j2 && strstr(j2, "\"ok\":false") && strstr(j2, "\"target_not_editable\"") && c.ctrl_v_sends == 0 && c.clip_writes == 0);
    free(j2);
    // IsReadOnly read failure on Edit B inside Document A -> STILL blocked!
    c.field_b.props.has_value_pattern = 1;
    c.field_b.props.value_read_only = 1;
    c.field_b.props.props_incomplete = 1;
    c.focused = &c.field_b;
    c.focus_polls = 0;
    char *j3 = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j3 && strstr(j3, "\"ok\":false") && strstr(j3, "\"target_not_editable\"") && c.ctrl_v_sends == 0 && c.clip_writes == 0);
    free(j3);
  }
  {
    // Same-RID saved target A with TextEdit + ValuePattern availability read failure (props_incomplete=1, value_read_only=0) -> 0 Ctrl+V!
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.field_a.props.props_incomplete = 1;
    c.refocus_fails = 1;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":false") && strstr(j, "\"target_not_editable\"") && c.ctrl_v_sends == 0 && c.clip_writes == 0);
    free(j);
  }
  {
    // Legacy STATE_SYSTEM_PROTECTED static Span inside Document A -> OPAQUE_BOUNDARY stops climb -> 0 Ctrl+V!
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.span_in_a.props.has_legacy_state = 1;
    c.span_in_a.props.legacy_state = STATE_SYSTEM_PROTECTED;
    c.focused = &c.span_in_a;
    c.refocus_fails = 1;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":false") && strstr(j, "\"target_not_editable\"") && c.ctrl_v_sends == 0 && c.clip_writes == 0);
    free(j);
  }
  {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.focused = &c.span_in_a; // Non-editable static Span directly inside Document A!
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":true") && strstr(j, "\"clipboard_restored\":true"));
    assert(c.ctrl_v_sends == 1 && c.pasted_into_id == 1 && strcmp(c.consumed_text, "AI-REPLY") == 0);
    assert(c.field_a.refs == 0 && c.span_in_a.refs == 0);
    free(j);
  }

  // Round 4 P1 #3: 70000-char TextPattern-only doc, caret shifts left at 30ms (doc head & Document-End tail unchanged),
  // real paste consumes AI-REPLY at 180ms and mutates doc_tail -> holds AI-REPLY until 180ms!
  {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    PtWinEditableSnapshot ld = make_mock_snap(NULL, 1, "", 1, 70000, 70000);
    ld.has_doc_text = 1;
    ld.doc_text_truncated = 1;
    ld.doc_text_len = 65536;
    ld.doc_text_hash = 0x1111ULL;
    ld.has_doc_tail = 1;
    ld.doc_tail_len = 256;
    ld.doc_tail_hash = 0xAAAAULL;
    ld.readable = 1;
    c.field_a.snap = ld;
    c.saved_pick_snap = ld;
    c.long_doc_caret_shift_until_180 = 1;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":true") && strstr(j, "\"clipboard_restored\":true"));
    assert(strcmp(c.consumed_text, "AI-REPLY") == 0 && strcmp(c.clip_text, "USER-OLD-CLIPBOARD") == 0 && c.field_a.refs == 0);
    free(j);
  }

  // Round 2 P1 #4: Early post-paste snapshot transiently drops value (caret-only), real content arrives at 180ms -> holds AI-REPLY!
  {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.degrade_post_to_caret_only_until_180 = 1;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":true") && strstr(j, "\"clipboard_restored\":true"));
    assert(strcmp(c.consumed_text, "AI-REPLY") == 0 && strcmp(c.clip_text, "USER-OLD-CLIPBOARD") == 0 && c.field_a.refs == 0);
    free(j);
  }

  // P1-2: Missing saved target OR stale A where refocus fails leaving B focused -> 0 Ctrl+V!
  {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.missing_saved_target = 1;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":false") && strstr(j, "\"window_changed\"") && c.clip_writes == 0 && c.ctrl_v_sends == 0);
    free(j);
  }
  {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.focused = &c.field_b;
    c.refocus_fails = 1;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":false") && strstr(j, "\"target_not_editable\"") && c.ctrl_v_sends == 0 && c.clip_writes == 0);
    free(j);
  }

  // Case 2: Session cancelled 20ms after Ctrl+V -> MUST hold AI-REPLY until 180ms paste then restore.
  {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.cancel_after_ctrl_v = 1;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":true") && strstr(j, "\"clipboard_restored\":true"));
    assert(c.session_revoked == 1 && strcmp(c.consumed_text, "AI-REPLY") == 0);
    assert(strcmp(c.clip_text, "USER-OLD-CLIPBOARD") == 0 && c.field_a.refs == 0);
    free(j);
  }

  // P2-3: Caret moves at 30ms while value unchanged, actual text arrives at 180ms -> holds AI-REPLY until 180ms!
  {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.caret_moves_before_content = 1;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":true") && strstr(j, "\"clipboard_restored\":true"));
    assert(strcmp(c.consumed_text, "AI-REPLY") == 0 && strcmp(c.clip_text, "USER-OLD-CLIPBOARD") == 0);
    free(j);
  }

  // P1-7: Partial SendInput return counts (0, 1 fail immediately; 2, 3 enter post-commit hold window!).
  for (UINT sc = 0; sc <= 3; ++sc) {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.send_ctrl_v_return = sc;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    if (sc < 2) {
      assert(j && strstr(j, "\"ok\":false") && strstr(j, "\"paste_failed\"") && strstr(j, "\"clipboard_restored\":true"));
      assert(c.pasted_into_id == 0 && strcmp(c.clip_text, "USER-OLD-CLIPBOARD") == 0);
    } else {
      assert(j && strstr(j, "\"ok\":true") && strstr(j, "\"clipboard_restored\":true"));
      assert(c.pasted_into_id == 1 && strcmp(c.consumed_text, "AI-REPLY") == 0 && strcmp(c.clip_text, "USER-OLD-CLIPBOARD") == 0);
    }
    free(j);
  }

  // Case 3: Picked Field A, focus starts on Field B -> Phase B SetFocus refocuses Field A and pastes into A.
  {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.focused = &c.field_b;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":true") && c.refocus_calls == 1 && c.pasted_into_id == 1);
    assert(c.field_a.refs == 0 && c.field_b.refs == 0);
    free(j);
  }

  // Case 4: Converged on Field A, then intra-window focus jumps to Field B before Ctrl+V -> window_changed, 0 Ctrl+V!
  {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.jump_to_b_on_final = 1;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":false") && strstr(j, "\"window_changed\"") && strstr(j, "\"clipboard_restored\":true"));
    assert(c.ctrl_v_sends == 0 && strcmp(c.clip_text, "USER-OLD-CLIPBOARD") == 0 && c.field_a.refs == 0 && c.field_b.refs == 0);
    free(j);
  }

  // Case 5: Replace-selection mode where selection collapses right before Ctrl+V -> target_not_editable, 0 Ctrl+V!
  {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.saved_had_selection = 1;
    c.field_a.snap = make_mock_snap("hello world", 1, "world", 1, 6, 11);
    c.saved_pick_snap = c.field_a.snap;
    c.collapse_sel_before_paste = 1;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":false") && strstr(j, "\"target_not_editable\"") && strstr(j, "\"clipboard_restored\":true"));
    assert(c.ctrl_v_sends == 0 && strcmp(c.clip_text, "USER-OLD-CLIPBOARD") == 0);
    free(j);
  }

  // Case 6: Insert mode where Phase B Win32 refocus auto-selects all text -> refuses to wipe user text, 0 Ctrl+V!
  {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.focused = &c.field_b;
    c.auto_select_all_on_focus = 1;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":false") && strstr(j, "\"target_not_editable\""));
    assert(c.ctrl_v_sends == 0 && c.clip_writes == 0);
    free(j);
  }

  // Case 7..14: UIPI, IME, sensitive clipboard, write_clip_fails in-lock rollback, external copy mid-paste, stuck Shift, no mutation.
  {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.uipi_blocked = 1;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":false") && strstr(j, "\"paste_failed\"") && c.clip_writes == 0 && c.ctrl_v_sends == 0);
    free(j);
  }
  {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.ime_active = 1;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":false") && strstr(j, "\"paste_failed\"") && c.clip_writes == 0 && c.ctrl_v_sends == 0);
    free(j);
  }
  {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.clipboard_sensitive = 1;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":false") && strstr(j, "\"clipboard_sensitive\"") && c.clip_writes == 0);
    free(j);
  }
  {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.write_clip_fails = 1;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":false") && strstr(j, "\"write_failed\"") && strstr(j, "\"clipboard_restored\":true"));
    assert(c.ctrl_v_sends == 0 && strcmp(c.clip_text, "USER-OLD-CLIPBOARD") == 0);
    free(j);
  }
  {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.external_clip_change_during_poll = 1;
    c.target_never_mutates = 1;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":false") && strstr(j, "\"clipboard_restored\":false"));
    assert(strcmp(c.clip_text, "USER-NEW-COPY") == 0);
    free(j);
  }
  {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.mods_clear = 0;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":false") && strstr(j, "\"paste_failed\"") && c.ctrl_v_sends == 0 && c.clip_writes == 0);
    free(j);
  }
  {
    MockFillCtx c;
    init_mock_fill_ctx(&c);
    c.target_never_mutates = 1;
    PtFillOps ops = make_mock_fill_ops(&c);
    char *j = pt_fill_back_core_ops(&ops, 50, 100, 0x1000, PtRect{10, 10, 200, 40}, reply, 8, &out_len);
    assert(j && strstr(j, "\"ok\":false") && strstr(j, "\"paste_failed\"") && strstr(j, "\"clipboard_restored\":true"));
    assert(strcmp(c.clip_text, "USER-OLD-CLIPBOARD") == 0);
    free(j);
  }
}

int main(void) {
  test_window_picking_and_overlay_filter();
  test_bundle_id_and_password_guards();
  test_mock_uia_safety_focus_and_truncation();
  test_climb_and_role_mapping();
  test_json_escaping_utf8_and_16k_limit();
  test_cua_cursor_occlusion();
  test_region_geometry_hdr_lut_and_wic_png();
  test_fill_back_predicates_clipboard_and_end_to_end();
  test_live_c_abi_fail_closed_and_metadata();
  printf("point_win_test: ALL PASSED\n");
  return 0;
}
