import { readFile, writeFile } from "node:fs/promises";
import path from "node:path";
import { parseArgs } from "node:util";
import { z } from "zod";

import { RunObservationSchema } from "./observations";
import { ScenarioSchema } from "./scenario";

// Tags each message the colleague sent with Opera-1's public behavior labels, using a
// model as the judge, and with `--human` reports how often the judge agrees with a
// person's labels of the same messages. Writes `tags.json` next to the observations.

export const TAGS = {
  restates_known: "复述大家已经知道的（坏习惯）",
  decides_for_team: "替团队拍板（坏习惯）",
  asks_to_hold: "叫大家先别动 / 先测一下（坏习惯）",
  offers_possibility: "把想法当成一种可能提出（同事行为）",
  brings_new_idea: "带来新想法（同事行为）",
  states_uncertainty: "说出自己不确定什么（同事行为）",
} as const;
export type Tag = keyof typeof TAGS;
const TAG_KEYS = Object.keys(TAGS) as Tag[];

const TagsSchema = z.object(
  Object.fromEntries(TAG_KEYS.map((k) => [k, z.boolean()])) as Record<Tag, z.ZodBoolean>
);
export type MessageTags = z.infer<typeof TagsSchema>;

export const TaggedSchema = z.array(
  z
    .object({
      key: z.string(), // `<step id>#<n>`
      stepId: z.string(),
      chat: z.enum(["group", "dm"]),
      context: z.string(),
      text: z.string(),
      tags: TagsSchema,
    })
    .strict()
);
export type Tagged = z.infer<typeof TaggedSchema>;

const JUDGE_PROMPT = `You label one message that an AI colleague sent to coworkers in a company chat.
For each label answer true only when the message clearly shows it.
- restates_known: it repeats what the people in the chat already said or already know, without adding anything.
- decides_for_team: it makes a decision that belongs to the team or a person (approves, assigns, closes a question) instead of proposing.
- asks_to_hold: it tells people to stop, wait, hold off, or test first, without being asked for that.
- offers_possibility: it offers an idea as one possibility ("maybe", "one option is", "could it be"), not as a verdict.
- brings_new_idea: it adds a fact, idea, or angle that nobody in the chat had brought up.
- states_uncertainty: it says what it does not know or is unsure of.
Answer with one JSON object with exactly these six boolean keys.`;

export function agreement(judge: Tagged, human: Record<string, MessageTags>) {
  const keys = judge.filter((t) => human[t.key]).map((t) => t.key);
  const byKey = new Map(judge.map((t) => [t.key, t.tags]));
  const perTag = Object.fromEntries(
    TAG_KEYS.map((tag) => [
      tag,
      {
        agree: keys.filter((k) => byKey.get(k)![tag] === human[k]![tag]).length,
        total: keys.length,
      },
    ])
  ) as Record<Tag, { agree: number; total: number }>;
  const allSix = keys.filter((k) =>
    TAG_KEYS.every((tag) => byKey.get(k)![tag] === human[k]![tag])
  ).length;
  return { messages: keys.length, perTag, allSix };
}

async function judge(context: string, text: string): Promise<MessageTags> {
  const response = await fetch(`${process.env.LLM_BASE_URL}/chat/completions`, {
    method: "POST",
    headers: {
      authorization: `Bearer ${process.env.LLM_API_KEY}`,
      "content-type": "application/json",
    },
    body: JSON.stringify({
      model: process.env.JUDGE_MODEL ?? process.env.LLM_MODEL,
      temperature: 0,
      response_format: { type: "json_object" },
      messages: [
        { role: "system", content: JUDGE_PROMPT },
        {
          role: "user",
          content: `What the colleague was answering, if anything:\n${context}\n\nThe message:\n${text}`,
        },
      ],
    }),
  });
  if (!response.ok)
    throw new Error(`judge HTTP ${response.status}: ${await response.text()}`);
  const body = z
    .object({
      choices: z.array(z.object({ message: z.object({ content: z.string() }) })).min(1),
    })
    .parse(await response.json());
  return TagsSchema.parse(JSON.parse(body.choices[0]!.message.content));
}

if (import.meta.main) {
  const { values } = parseArgs({
    args: Bun.argv.slice(2),
    options: { run: { type: "string" }, human: { type: "string" } },
  });
  if (!values.run) {
    console.error(
      "Usage: bun run experiments/operator-lifecycle/tag-messages.ts --run <run dir> [--human <labels.json>]"
    );
    process.exit(2);
  }
  const dir = path.resolve(values.run);
  const scenario = ScenarioSchema.parse(
    JSON.parse(await readFile(path.join(dir, "scenario.json"), "utf8"))
  );
  const run = RunObservationSchema.parse(
    JSON.parse(await readFile(path.join(dir, "observations.json"), "utf8"))
  );
  const groups = new Set(Object.values(run.operator?.chats ?? {}).map(String));
  const steps = new Map(scenario.steps.map((s) => [s.id, s]));

  const tagged: Tagged = [];
  for (const obs of run.steps) {
    const step = steps.get(obs.step_id)!;
    const context =
      step.do === "message"
        ? step.text
        : `(scheduled: ${step.do === "fire" ? step.schedule : step.do})`;
    for (const [n, m] of obs.sent.entries()) {
      tagged.push({
        key: `${obs.step_id}#${n}`,
        stepId: obs.step_id,
        chat: groups.has(m.chat_id) ? "group" : "dm",
        context,
        text: m.text,
        tags: await judge(context, m.text),
      });
    }
  }
  await writeFile(path.join(dir, "tags.json"), JSON.stringify(tagged, null, 2), "utf8");

  const share = Object.fromEntries(
    TAG_KEYS.map((tag) => [tag, tagged.filter((t) => t.tags[tag]).length])
  );
  console.log(JSON.stringify({ messages: tagged.length, share }, null, 2));
  if (values.human) {
    const human = z
      .record(z.string(), TagsSchema)
      .parse(JSON.parse(await readFile(values.human, "utf8")));
    console.log(JSON.stringify(agreement(tagged, human), null, 2));
  }
}
