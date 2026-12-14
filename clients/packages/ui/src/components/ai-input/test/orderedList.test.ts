import { describe, expect, it } from "vitest";
import { getOrderedListNewlineEdit } from "../orderedList";

describe("getOrderedListNewlineEdit", () => {
  it("continues numbered items with incremented index and preserved indentation", () => {
    expect(getOrderedListNewlineEdit("1. first", 8, 8)).toEqual({
      kind: "continue",
      insertText: "\n2. ",
    });
    expect(getOrderedListNewlineEdit("  9. item", 9, 9)).toEqual({
      kind: "continue",
      insertText: "\n  10. ",
    });
    expect(getOrderedListNewlineEdit("\t01. padded", 11, 11)).toEqual({
      kind: "continue",
      insertText: "\n\t2. ",
    });
    expect(getOrderedListNewlineEdit("999999999. max", 14, 14)).toEqual({
      kind: "continue",
      insertText: "\n1000000000. ",
    });
  });

  it("splits text when caret is in the middle or replaces non-collapsed selection", () => {
    expect(getOrderedListNewlineEdit("1. foobar", 6, 6)).toEqual({
      kind: "continue",
      insertText: "\n2. ",
    });
    expect(getOrderedListNewlineEdit("1. foo", 3, 3)).toEqual({
      kind: "continue",
      insertText: "\n2. ",
    });
    expect(getOrderedListNewlineEdit("1. foobar", 6, 9)).toEqual({
      kind: "continue",
      insertText: "\n2. ",
    });
    expect(getOrderedListNewlineEdit("1. foo", 3, 6)).toEqual({
      kind: "continue",
      insertText: "\n2. ",
    });
    expect(getOrderedListNewlineEdit("1. foo", 6, 3)).toEqual({
      kind: "continue",
      insertText: "\n2. ",
    });
  });

  it("exits the list when an empty item receives a collapsed newline", () => {
    expect(getOrderedListNewlineEdit("1. a\n2. ", 8, 8)).toEqual({
      kind: "exit",
      deleteStart: 5,
      deleteEnd: 8,
    });
    expect(getOrderedListNewlineEdit("1. ", 3, 3)).toEqual({
      kind: "exit",
      deleteStart: 0,
      deleteEnd: 3,
    });
    expect(getOrderedListNewlineEdit("1. a\n2. \nmore", 8, 8)).toEqual({
      kind: "exit",
      deleteStart: 5,
      deleteEnd: 8,
    });
    expect(getOrderedListNewlineEdit("  2. \t ", 5, 5)).toEqual({
      kind: "exit",
      deleteStart: 0,
      deleteEnd: 7,
    });
  });

  it("ignores non-list lines, missing space after dot, 10+ digit numbers, and mid-prefix carets", () => {
    expect(getOrderedListNewlineEdit("plain text", 10, 10)).toBeNull();
    expect(getOrderedListNewlineEdit("1.0", 3, 3)).toBeNull();
    expect(getOrderedListNewlineEdit("v1.2", 4, 4)).toBeNull();
    expect(getOrderedListNewlineEdit("1.foo", 5, 5)).toBeNull();
    expect(getOrderedListNewlineEdit("1234567890. too long", 20, 20)).toBeNull();
    expect(getOrderedListNewlineEdit("1. foo", 1, 1)).toBeNull();
    expect(getOrderedListNewlineEdit("1. foo", 2, 2)).toBeNull();
  });
});
