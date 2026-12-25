import "@comma/app/styles.css";
import { CommaI18nProvider } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { InlineTask } from "@comma/ui/components/inline-task";
import { TaskCard } from "@comma/ui/components/task-board";
import {
  TaskCompactList,
  TaskCompactListRow,
  taskStatusIcon,
  type TaskStatusBucket,
} from "@comma/ui/components/task-workspace";
import { CircleCheckIcon } from "@comma/ui/components/icons";
import { taskCardSurface } from "@comma/ui/components/task-board/styles";
import type { ReactNode } from "react";
import { createRoot } from "react-dom/client";
import {
  AgentCard,
  AgentCardFoot,
  AgentCardHead,
} from "../../../../../../packages/app/src/components/chat/agent-card/AgentCard";
import type { LabelPresetColor } from "../../../../../../packages/app/src/components/tasks/labelColor";
import {
  TaskLabelChip,
  TaskPlatformChip,
} from "../../../../../../packages/app/src/components/tasks/taskChips";

/** A piece's size in the window to its size in the app. */
const scale = 1.1;

const labels = {
  Health: "success",
  Home: "orange",
  People: "pink",
  Trips: "indigo",
} as const satisfies Record<string, LabelPresetColor>;
type Label = keyof typeof labels;

function Chip({ label }: { label: Label }) {
  return <TaskLabelChip color={labels[label]} name={label} />;
}

/** A label on its own, on the white of a card. */
function Tag({ label }: { label: Label }) {
  return (
    <span className="flex rounded-full bg-primary">
      <Chip label={label} />
    </span>
  );
}

function Card({
  from,
  label,
  running = false,
  title,
}: {
  from?: "comma" | "telegram";
  label: Label;
  running?: boolean;
  title: string;
}) {
  return (
    <TaskCard
      badges={
        <>
          <Chip label={label} />
          {from ? (
            <TaskPlatformChip
              label={from === "comma" ? "Comma" : "Telegram"}
              origin={from}
            />
          ) : null}
        </>
      }
      icon={taskStatusIcon(running ? "in_progress" : "done")}
      title={title}
    />
  );
}

/** The app's bubble is grey: here it is as white as the cards, with their edge. */
const white = {
  background: "var(--color-bg-primary)",
  boxShadow: "inset 0 0 0 0.5px var(--color-border-primary), var(--shadow-xs)",
};

/** The app has no card for a day or a count: these are its card, type and colours. */
const surface = `box-border flex flex-col text-left ${taskCardSurface}`;

function Evening() {
  return (
    <div className={surface} style={{ padding: "12px 12px 28px" }}>
      <span className="text-right text-xs font-semibold text-error-primary">
        FRIDAY
      </span>
      <span className="text-right text-display-xs font-semibold text-primary">19</span>
      <span className="mt-auto text-right text-sm text-secondary">Nina 19:30</span>
    </div>
  );
}

function Count() {
  return (
    <div className={surface} style={{ height: 72, padding: "8px 12px" }}>
      <span className="text-display-xs font-semibold text-primary">12</span>
      <span className="mt-auto flex items-center gap-xs text-sm text-secondary">
        <CircleCheckIcon className="size-4 text-fg-success-primary" />
        Finished
      </span>
    </div>
  );
}

function task(title: string, statusBucket: TaskStatusBucket) {
  return { activityStatus: "", id: title, statusBucket, title, updatedAt: 0 };
}

/**
 * What a personal agent gets done, in a heap under the icons, as heavy on the left as on the right: it knows the
 * person's people and habits, works while they sleep, and asks first. The pieces are the app's own components, so they
 * look as they do in the app. Every piece lies on the ones under it, and none hangs in the air. The heap stands above
 * the lowest 64 points, which Finder's tab and path bars hide; the window's edges cut the outer stacks.
 * `at`: the piece's centre and its turn in degrees. `width`, `height`: in the app's points; a height longer than the
 * piece's own reaches behind the piece below, so that no gap shows between the two.
 */
const heap: {
  at: [x: number, y: number, turn: number];
  height?: number;
  id: string;
  node: ReactNode;
  width?: number;
}[] = [
  { at: [-14, 330, -4], height: 120, id: "evening", node: <Evening />, width: 126 },
  {
    at: [-58, 412, 0],
    id: "dinner-time",
    node: <Card from="comma" label="People" title="Find a time for dinner" />,
    width: 200,
  },
  {
    at: [162, 332, -4],
    height: 118,
    id: "ask",
    node: (
      <AgentCard compact titleId="ask">
        <AgentCardHead
          reason="The usual table?"
          title="Dinner with Nina"
          titleId="ask"
        />
        <AgentCardFoot
          actions={
            <>
              <Button hierarchy="tertiary-gray" size="small">
                Not now
              </Button>
              <Button hierarchy="primary" size="small">
                Approve
              </Button>
            </>
          }
        />
      </AgentCard>
    ),
    width: 196,
  },
  {
    at: [160, 412, 0],
    id: "passport",
    node: <Card from="telegram" label="Home" title="Renew my passport" />,
    width: 204,
  },
  {
    at: [340, 300, -4],
    id: "taxes",
    node: (
      <div className="comma-chat-message-user comma-chat-message-other">
        <div className="comma-chat-user-bubble" style={white}>
          On it:
          <InlineTask
            link={<span style={{ background: "var(--color-bg-tertiary)" }} />}
            showHoverPreview={false}
            task={task("Your taxes", "in_progress")}
          />
        </div>
      </div>
    ),
    width: 200,
  },
  { at: [404, 310.5, 3], id: "trips", node: <Tag label="Trips" /> },
  {
    at: [348, 383, 0],
    id: "list",
    node: (
      <TaskCompactList>
        <TaskCompactListRow task={task("Paid the rent", "done")} />
        <TaskCompactListRow task={task("Moved lunch", "done")} />
        <TaskCompactListRow task={task("Call Mom", "needs_review")} />
      </TaskCompactList>
    ),
    width: 150,
  },
  {
    at: [537, 348, 5],
    height: 80,
    id: "flight",
    node: <Card from="comma" label="Trips" title="Move a delayed flight" />,
    width: 200,
  },
  {
    at: [524, 412, 0],
    id: "party",
    node: <Card label="People" title="Plan Mia’s party" />,
    width: 186,
  },
  { at: [686, 293, -6], id: "health", node: <Tag label="Health" /> },
  { at: [704, 346, -3], id: "count", node: <Count />, width: 112 },
  {
    at: [730, 412, 0],
    id: "hotels",
    node: <Card from="comma" label="Trips" running title="Shortlist hotels" />,
    width: 200,
  },
];

function Arrow({ x, y }: { x: number; y: number }) {
  return (
    <svg
      fill="none"
      height="24"
      stroke="var(--color-text-primary)"
      strokeLinecap="round"
      strokeLinejoin="round"
      strokeWidth="3"
      style={{ left: x - 30, position: "absolute", top: y - 12 }}
      viewBox="0 0 60 24"
      width="60"
    >
      {[0.16, 0.36, 0.7].map((opacity, index) => (
        <path
          d={`M${12 + index * 14} 3l9 9-9 9`}
          key={opacity}
          strokeOpacity={opacity}
        />
      ))}
    </svg>
  );
}

createRoot(document.querySelector("#root")!).render(
  <CommaI18nProvider locale="en">
    <div
      style={{ background: "#fff", inset: 0, overflow: "hidden", position: "fixed" }}
    >
      <Arrow x={340} y={106} />
      {heap.map(({ at: [x, y, turn], height, id, node, width }) => (
        <div
          data-piece={id}
          key={id}
          style={{
            display: "grid",
            filter: "drop-shadow(0 1px 2px rgb(0 0 0 / 0.04))",
            gridTemplateColumns: "minmax(0, 1fr)",
            height,
            left: x,
            position: "absolute",
            rotate: `${turn}deg`,
            scale,
            top: y,
            translate: "-50% -50%",
            width: width ?? "max-content",
          }}
        >
          {node}
        </div>
      ))}
    </div>
  </CommaI18nProvider>
);
