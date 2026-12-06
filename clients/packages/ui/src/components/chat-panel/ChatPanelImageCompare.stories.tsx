import type { Meta, StoryObj } from "@storybook/react-vite";
import { ChatPanelImageCompare, ChatPanelImageComparisons } from "../index";

// A checkout screen whose pay button changed: its colour, its label and the note under it.
const checkout = (
  { button, label, note }: { button: string; label: string; note: string },
  width = 800,
  height = 600
) =>
  `data:image/svg+xml,${encodeURIComponent(
    `<svg xmlns="http://www.w3.org/2000/svg" width="${width}" height="${height}" viewBox="0 0 ${width} ${height}" font-family="sans-serif">` +
      `<rect width="${width}" height="${height}" fill="#f6f7f9"/>` +
      `<rect x="40" y="40" width="${width - 80}" height="${height - 80}" rx="16" fill="#ffffff" stroke="#e3e5e8"/>` +
      `<text x="80" y="110" font-size="28" font-weight="700" fill="#16181d">Checkout</text>` +
      `<text x="80" y="170" font-size="18" fill="#5b5e63">Pro plan, yearly</text>` +
      `<text x="${width - 80}" y="170" font-size="18" fill="#16181d" text-anchor="end">$96.00</text>` +
      `<rect x="80" y="200" width="${width - 160}" height="1" fill="#e3e5e8"/>` +
      `<text x="80" y="250" font-size="18" fill="#5b5e63">Card</text>` +
      `<rect x="80" y="270" width="${width - 160}" height="56" rx="10" fill="#fafafa" stroke="#e3e5e8"/>` +
      `<text x="100" y="305" font-size="18" fill="#16181d">4242 4242 4242 4242</text>` +
      `<rect x="80" y="390" width="${width - 160}" height="60" rx="12" fill="${button}"/>` +
      `<text x="${width / 2}" y="428" font-size="20" font-weight="700" fill="#ffffff" text-anchor="middle">${label}</text>` +
      `<text x="${width / 2}" y="490" font-size="15" fill="#5b5e63" text-anchor="middle">${note}</text>` +
      `</svg>`
  )}`;

const before = {
  alt: "checkout-before.png",
  fileSize: 40_600,
  src: checkout({ button: "#8a8f98", label: "Submit", note: "" }),
};
const after = {
  alt: "checkout.png",
  fileSize: 42_900,
  src: checkout({
    button: "#205bff",
    label: "Pay $96.00",
    note: "You can cancel at any time.",
  }),
};

const meta = {
  title: "App components/Chat panel image compare",
  component: ChatPanelImageCompare,
  parameters: {
    layout: "padded",
  },
  args: { after, before, title: "checkout.png" },
  decorators: [
    // An agent's reply: as wide as the chat allows, the pair at its start.
    (Story) => (
      <div className="mx-auto flex w-full max-w-160 flex-col items-start">
        <Story />
      </div>
    ),
  ],
} satisfies Meta<typeof ChatPanelImageCompare>;

export default meta;
type Story = StoryObj<typeof meta>;

export const BeforeAndAfter: Story = {};

/** The screen grew taller: what only the after image covers counts as changed. */
export const DifferentSizes: Story = {
  args: {
    after: {
      ...after,
      src: checkout(
        { button: "#205bff", label: "Pay $96.00", note: "You can cancel at any time." },
        800,
        720
      ),
    },
    defaultMode: "difference",
  },
};

/** A phone screen: taller than the card is wide. */
export const TallScreens: Story = {
  args: {
    after: {
      ...after,
      src: checkout(
        { button: "#205bff", label: "Pay $96.00", note: "You can cancel at any time." },
        390,
        844
      ),
    },
    before: {
      ...before,
      src: checkout({ button: "#8a8f98", label: "Submit", note: "" }, 390, 844),
    },
  },
};

/** One message with two changes: the viewer of either card goes to the other. */
export const SeveralChanges: Story = {
  render: () => (
    <div className="flex w-full max-w-(--container-sm) flex-col gap-lg">
      <ChatPanelImageComparisons
        comparisons={[
          { after, before, id: "checkout", title: "checkout.png" },
          {
            after: {
              ...after,
              alt: "checkout-phone.png",
              src: checkout(
                {
                  button: "#205bff",
                  label: "Pay $96.00",
                  note: "You can cancel at any time.",
                },
                390,
                844
              ),
            },
            before: {
              ...before,
              alt: "checkout-phone-before.png",
              src: checkout({ button: "#8a8f98", label: "Submit", note: "" }, 390, 844),
            },
            id: "checkout-phone",
            title: "checkout-phone.png",
          },
        ]}
      />
    </div>
  ),
};
