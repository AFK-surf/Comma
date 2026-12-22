import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { test } from "node:test";
import assert from "node:assert/strict";
import { check } from "./check-pion-guards.mjs";

const call = 'comma_app::en_zh("A", "甲")';
const button = "let _ = comma_ui::icon_button_node(parent, icon, label, press)";
const ignored = "match result {\n  Ok(_) => ()\n  Err(_) => ()\n}";
const app = "comma_app/src/pages/new.pion";

for (const [name, file, fresh, example] of [
  ["en_zh", "comma_mobile/src/root.pion", "new/src/pages/example.pion", call],
  ["tooltip", "comma_ui/src/slider.pion", app, button],
  ["ignored_result", "comma_app/src/office_preview_test.pion", "new/example_test.pion", ignored],
]) {
  test(name + " accepts one at its cap, rejects two and rejects a new file", () => {
    const atCap = check([[file, example]]);
    assert.deepEqual(atCap.errors, []);
    assert.ok(!atCap.notes.some((note) => note.startsWith(file)));
    const over = check([[file, example + "\n" + example]]);
    assert.ok(over.errors.some((error) => error.includes(file + ":") && error.includes(name + " (2/1)")));
    const added = check([[fresh, "\n" + example]]);
    assert.equal(added.errors.length, 1);
    const line = name === "ignored_result" ? 3 : 2;
    assert.ok(added.errors[0].startsWith("packages/" + fresh + ":" + line + ": " + name + " (1/0): "));
  });

  test(name + " advises removing a zero or deleted cap without failing", () => {
    for (const files of [[["pkg/src/other.pion", ""]], [[file, ""]]]) {
      const { errors, notes } = check(files);
      assert.deepEqual(errors, []);
      assert.ok(notes.includes(file + ": lower " + name + " cap from 1 to 0"));
    }
  });
}

test("counts calls on the same line and only exempts the definition in common", () => {
  const { errors } = check([
    ["comma_app/src/common.pion", "pub fn en_zh(a, b) { a }\n" + call + " + " + call],
    ["comma_mobile/src/apps.pion", call],
    ["comma_app/src/example_test.pion", call],
  ]);
  assert.equal(errors.length, 2);
  for (const error of errors) assert.match(error, /common\.pion:2: en_zh \(2\/0\)/);
});

test("ignores comments and escaped strings without shifting lines", () => {
  const example = [button, call, "Ok(_) => (); Err(_) => ()"].join(" ");
  const text = "// " + example + "\n/*\n" + example + "\n*/\n" + JSON.stringify(example);
  assert.deepEqual(check([[app, text], ["pkg/x_test.pion", text]]).errors, []);
  assert.match(check([[app, text + "\nen_zh /* note */ (a,b)"]]).errors[0], /:6: en_zh/);
});

test("only explicit discards of known button anchors in app and ui", () => {
  for (const fn of ["shell_icon_button_node", "shell_icon_button_node_toggle", "toolbar_icon_button"]) {
    const source = "let _ =\n  " + fn + "(p, i, l, f)";
    assert.equal(check([[app, source]]).errors.length, 1);
    assert.deepEqual(check([["comma_mobile/src/a.pion", source]]).errors, []);
  }
  const bound = button.replace("let _", "let b") + "\ncomma_ui::tooltip_node(layer, b, label)";
  assert.deepEqual(check([[app, bound]]).errors, []);
});

test("a negative test can expect Err, and a positive test can report it", () => {
  const negative = 'Ok(_) => debug_assert(false, "unexpected success"); Err(_) => ()';
  const positive = "Ok(_) => (); Err(e) => debug_assert(false, e.message)";
  assert.deepEqual(check([["pkg/test/x_test.pion", negative + "\n" + positive], [app, ignored]]).errors, []);
});

test("a quote character or escaped quote cannot hide the next call", () => {
  for (const prefix of ["write_char('\"')", '"a\\"b en_zh("']) {
    const { errors } = check([[app, prefix + "\n" + call]]);
    assert.equal(errors.length, 1);
    assert.match(errors[0], /:2: en_zh/);
  }
});

test("only whole names count and only common.pion can define en_zh", () => {
  assert.deepEqual(check([[app, "my_en_zh(a,b)"], ["pkg/x_test.pion", call]]).errors, []);
  assert.equal(check([[app, "pub fn en_zh(a,b) { a }"]]).errors.length, 1);
});

test("empty result arms with an explicit semicolon still count", () => {
  const { errors } = check([["pkg/x_test.pion", "Ok(_) => (); Err(_) => ()"]]);
  assert.equal(errors.length, 1);
  assert.match(errors[0], /ignored_result/);
});

test("scanning no files fails instead of suggesting removal of every cap", () => {
  const { errors, notes } = check([]);
  assert.match(errors[0], /No \.pion files/);
  assert.deepEqual(notes, []);
});

test("the CLI scans the real packages from outside the workspace root", () => {
  const script = fileURLToPath(new URL("./check-pion-guards.mjs", import.meta.url));
  const result = spawnSync(process.execPath, [script], { cwd: new URL(".", import.meta.url), encoding: "utf8" });
  assert.equal(result.status, 0, result.stderr);
});
