# Comma UI Package Guide

Figma source: `VnkgBb2xCr5bRp4KHrLrqs` ([Comma Design System](https://www.figma.com/design/VnkgBb2xCr5bRp4KHrLrqs/Comma-Design-System)).

Icons use **Central Icons** npm packages (`@central-icons-react/...`), not exported SVGs. Record each icon in `src/components/icons/iconRegistry.ts` with a real Figma node id when it comes from Figma, plus its Figma name, variant, and npm import. If an implementation-only icon has no Figma node yet, mark it as `source: "central"` instead of inventing a placeholder node id. Helpers live in `centralIconVariants.ts`.

## Get the icon name

Read Figma `data-name` on the icon instance. Map its first phrase to the npm export and confirm the variant at stroke 2.
Register the icon and use `createCentralIcon`. The shared token owns stroke width and icon geometry. Use `comma-icon-slot` for a fixed-size wrapper.
Keep optical sub-stroke ratios. Fill-only icons use the stroke-2 package.

```sh
pnpm exec vitest run packages/ui/src/components/icons
```
