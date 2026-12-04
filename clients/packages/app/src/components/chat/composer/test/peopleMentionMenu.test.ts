import { requestMentionPlainText, shareMentionPlainText } from "@comma/core/chat";
import { filterAiInputMenuGroups } from "@comma/ui/components/ai-input";
import { describe, expect, it } from "vitest";
import { peopleMentionMenu } from "../peopleMentionMenu";

const labels = {
  peopleGroupLabel: "People",
  collaborateLabel: "Collaborate",
  collaborateHint: "One task, both of you.",
  requestLabel: "Request their Comma",
  requestHint: "Their Comma does it.",
  noResultsLabel: "No results",
};

describe("peopleMentionMenu", () => {
  it("merges shares and requests per person into one People group with a second-level choice menu", () => {
    const group = peopleMentionMenu(
      [
        { userId: "usr_cat", name: "CatsJuice", email: "cats@cue.surf" },
        { userId: "usr_px", name: "Peng Xiao", email: "px@cue.surf" },
      ],
      [
        {
          grantId: "trg_px",
          userId: "usr_px",
          name: "Peng Xiao",
          workspace: "Peng's Workspace",
          full: false,
          email: "px@cue.surf",
        },
        {
          grantId: "trg_cat",
          userId: "usr_cat",
          name: "CatsJuice",
          workspace: "Cats",
          full: false,
          email: "cats@cue.surf",
        },
      ],
      labels,
      () => null
    );

    expect(group.id).toBe("people");
    expect(group.label).toBe("People");
    expect(
      group.items.map((item) => [item.id, item.label, item.browseGroupId])
    ).toEqual([
      ["person:user:usr_cat", "CatsJuice", "person:user:usr_cat"],
      ["person:user:usr_px", "Peng Xiao", "person:user:usr_px"],
    ]);

    const catsBrowse = group.items[0]?.browse;
    expect(catsBrowse?.compact).toBe(true);
    expect(catsBrowse?.title).toBe("CatsJuice");
    expect(catsBrowse?.searchPlaceholder).toBe("CatsJuice");
    expect(
      catsBrowse?.groups[0]?.items.map((choice) => ({
        id: choice.id,
        label: choice.label,
        tooltip: choice.tooltip,
        tokenLabel: choice.tokenLabel,
        plainText: choice.plainText,
        data: choice.data,
      }))
    ).toEqual([
      {
        id: "share:usr_cat",
        label: "Collaborate",
        tooltip: "One task, both of you.",
        tokenLabel: "CatsJuice",
        plainText: shareMentionPlainText("CatsJuice", "usr_cat"),
        data: { kind: "share", userId: "usr_cat" },
      },
      {
        id: "request:trg_cat",
        label: "Request their Comma",
        tooltip: "Their Comma does it.",
        tokenLabel: "CatsJuice",
        plainText: requestMentionPlainText("CatsJuice", "trg_cat"),
        data: { kind: "request", grantId: "trg_cat" },
      },
    ]);
  });

  it("picks directly when a person only has one available action and omits full-only targets", () => {
    const group = peopleMentionMenu(
      [
        { userId: "usr_alice", name: "Alice", email: "alice@cue.surf" },
        { userId: "usr_bob", name: "Bob", email: "bob@cue.surf" },
      ],
      [
        {
          grantId: "trg_bob",
          userId: "usr_bob",
          name: "Bob",
          workspace: "Bob's",
          full: true,
        },
        {
          grantId: "trg_charlie",
          name: "Charlie",
          workspace: "Charlie's",
          full: false,
        },
        {
          grantId: "trg_full_only",
          name: "Bo",
          workspace: "Bo's",
          full: true,
        },
      ],
      labels,
      () => null
    );

    expect(
      group.items.map((item) => ({
        id: item.id,
        label: item.label,
        hasBrowse: Boolean(item.browse || item.browseGroupId),
        plainText: item.plainText,
      }))
    ).toEqual([
      {
        id: "share:usr_alice",
        label: "Alice",
        hasBrowse: false,
        plainText: shareMentionPlainText("Alice", "usr_alice"),
      },
      {
        id: "share:usr_bob",
        label: "Bob",
        hasBrowse: false,
        plainText: shareMentionPlainText("Bob", "usr_bob"),
      },
      {
        id: "request:trg_charlie",
        label: "Charlie",
        hasBrowse: false,
        plainText: requestMentionPlainText("Charlie", "trg_charlie"),
      },
    ]);
  });

  it("disambiguates multiple workspaces for one person in the second level and duplicate names in the first level", () => {
    const group = peopleMentionMenu(
      [
        { userId: "usr_1", name: "Alex", email: "alex1@cue.surf" },
        { userId: "usr_2", name: "Alex", email: "alex2@cue.surf" },
      ],
      [
        {
          grantId: "trg_1a",
          userId: "usr_1",
          name: "Alex",
          workspace: "Design",
          full: false,
        },
        {
          grantId: "trg_1b",
          userId: "usr_1",
          name: "Alex",
          workspace: "Ops",
          full: false,
        },
      ],
      labels,
      () => null
    );

    expect(group.items.map((item) => [item.label, item.description])).toEqual([
      ["Alex", "alex1@cue.surf"],
      ["Alex", "alex2@cue.surf"],
    ]);
    expect(
      group.items[0]?.browse?.groups[0]?.items.map((choice) => [
        choice.label,
        choice.description,
      ])
    ).toEqual([
      ["Collaborate", undefined],
      ["Request their Comma", "Design"],
      ["Request their Comma", "Ops"],
    ]);
  });

  it("matches by name, email, or workspace and ignores opaque ids", () => {
    const group = peopleMentionMenu(
      [{ userId: "usr_xyz99", name: "CatsJuice", email: "cats@cue.surf" }],
      [
        {
          grantId: "trg_abc88",
          userId: "usr_xyz99",
          name: "CatsJuice",
          workspace: "Cats HQ",
          full: false,
        },
      ],
      labels,
      () => null
    );
    const search = (query: string) =>
      filterAiInputMenuGroups(
        { id: "mentions", trigger: "@", label: "Mentions", groups: [group] },
        query
      ).flatMap((section) => section.items.map((item) => item.label));

    expect(search("cats")).toEqual(["CatsJuice"]);
    expect(search("cats@cue.surf")).toEqual(["CatsJuice"]);
    expect(search("Cats HQ")).toEqual(["CatsJuice"]);
    expect(search("usr_xyz99")).toEqual([]);
    expect(search("trg_abc88")).toEqual([]);
  });
});
