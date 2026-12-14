import type { BftTriageKnowledge } from "./api";
import { messages } from "./messages";

/*
 * Triage knowledge presentation rules, kept apart from `TriageKnowledge.tsx`
 * so they can be unit-tested independently.
 */

const t = messages.triage;

export function evidenceText(entry: {
  confidence: string | null;
  source_count: number | null;
}) {
  const confidence =
    (t.confidence as Record<string, string>)[entry.confidence ?? ""] ??
    t.confidence.unknown;
  return `${confidence} · ${t.citedSources(entry.source_count ?? 0)}`;
}

// ---- Knowledge ----

export type KnowledgeKind = "person" | "project" | "decision" | "context";
type Assertion = BftTriageKnowledge["assertions"][number];

export interface KnowledgeRow {
  id: string;
  kind: KnowledgeKind;
  name: string;
  summary: string;
  role: string | null;
  sourceRef: string | null;
  assertions: Assertion[];
  uses: Assertion["uses"];
}

const kindRank: Record<KnowledgeKind, number> = {
  person: 0,
  project: 1,
  decision: 2,
  context: 3,
};

/** People and projects named by sourced assertions or membership, then decisions. */
export function knowledgeRows(knowledge: BftTriageKnowledge): KnowledgeRow[] {
  const rows = new Map<string, KnowledgeRow>();
  for (const member of knowledge.members) {
    rows.set(`person:${member.id}`, {
      id: `person-${member.id}`,
      kind: "person",
      name: member.name,
      summary: t.projectMember,
      role: member.role,
      sourceRef: member.source_ref,
      assertions: [],
      uses: [],
    });
  }
  for (const assertion of knowledge.assertions) {
    for (const subject of assertion.subjects) {
      const key = `${subject.kind}:${subject.id}`;
      const row = rows.get(key) ?? {
        id: `${subject.kind}-${subject.id}`,
        kind: subject.kind,
        name: subject.name,
        summary: "",
        role: null,
        sourceRef: null,
        assertions: [],
        uses: [],
      };
      if (!row.assertions.some((other) => other.id === assertion.id))
        row.assertions.push(assertion);
      rows.set(key, row);
    }
  }
  const entities = [...rows.values()].map((row) => {
    const uses = row.assertions.flatMap((assertion) => assertion.uses);
    return {
      ...row,
      summary: row.assertions.length
        ? t.sourcedAssertions(row.assertions.length)
        : row.summary,
      uses: uses.filter(
        (use, index) => uses.findIndex((other) => other.id === use.id) === index
      ),
    };
  });
  const decisions = knowledge.assertions
    .filter((assertion) => assertion.kind === "decision")
    .map(
      (assertion): KnowledgeRow => ({
        id: `decision-${assertion.id}`,
        kind: "decision",
        name: assertion.content,
        summary: assertion.subjects.map((subject) => subject.name).join(" · "),
        role: null,
        sourceRef: null,
        assertions: [assertion],
        uses: assertion.uses,
      })
    );
  return [...entities, ...decisions].toSorted(
    (a, b) => kindRank[a.kind] - kindRank[b.kind] || a.name.localeCompare(b.name)
  );
}

export function knowledgeCounts(
  knowledge: BftTriageKnowledge
): Record<KnowledgeKind, number> {
  const subjects = (kind: string) =>
    knowledge.assertions.flatMap((a) =>
      a.subjects.filter((s) => s.kind === kind).map((s) => s.id)
    );
  const imported = (kind: KnowledgeKind) =>
    knowledge.imported.items.filter((item) => item.kind === kind).length;
  return {
    person:
      new Set([...knowledge.members.map((m) => m.id), ...subjects("person")]).size +
      imported("person"),
    project: new Set(subjects("project")).size + imported("project"),
    decision:
      knowledge.assertions.filter((a) => a.kind === "decision").length +
      knowledge.retained.filter((r) => r.kind === "decision").length +
      imported("decision"),
    context:
      knowledge.retained.filter((r) => r.kind === "context").length +
      imported("context"),
  };
}

/** Case-insensitive match of `query` against any of `texts`. */
export const matches = (query: string, ...texts: (string | null | undefined)[]) =>
  query.trim() === "" ||
  texts.some((text) => text?.toLowerCase().includes(query.trim().toLowerCase()));
