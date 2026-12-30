import { cardIconDefaults, viewLogos } from "@comma/chat-contract/dynamic-ui-cards";
import { VIEW_BRANDS } from "@comma/chat-contract/dynamic-ui-view";
import {
  BellIcon,
  BranchIcon,
  CalendarIcon,
  CircleCheckIcon,
  CircleInfoIcon,
  ClockIcon,
  CircleCheckFilledIcon,
  CircleDashedIcon,
  CircleXFilledIcon,
  FileTextIcon,
  GitCommitIcon,
  LoadingCircleIcon,
  MapPinIcon,
  MergedIcon,
  MessageCircleIcon,
  PeopleGroupIcon,
  PullRequestIcon,
  RecordIcon,
} from "@comma/ui/components/icons";
import { viewLogoMarkup } from "@comma/ui/components/provider-brand-logos/viewLogoMarkup";
import { ToastWarningIcon } from "@comma/ui/components/toast/ToastIcons";
import { renderToStaticMarkup } from "react-dom/server";
import { expect, it } from "vitest";
import { cardIconMarkup } from "../cardHost";

it("the glyphs the phone host page carries are the ones this app draws", () => {
  // Phones start a widget with no icons; the shared host page gives it these.
  // Regenerate with `pnpm --filter @comma/chat-contract generate:card-icon-defaults`.
  expect(cardIconDefaults).toEqual({
    ...cardIconMarkup(),
    clock: renderToStaticMarkup(<ClockIcon />),
    info: renderToStaticMarkup(<CircleInfoIcon />),
    calendar: renderToStaticMarkup(<CalendarIcon />),
    location: renderToStaticMarkup(<MapPinIcon />),
    bell: renderToStaticMarkup(<BellIcon />),
    "git-pr": renderToStaticMarkup(<PullRequestIcon />),
    "git-merge": renderToStaticMarkup(<MergedIcon />),
    "git-commit": renderToStaticMarkup(<GitCommitIcon />),
    "git-branch": renderToStaticMarkup(<BranchIcon />),
    "circle-dot": renderToStaticMarkup(<RecordIcon />),
    "file-text": renderToStaticMarkup(<FileTextIcon />),
    users: renderToStaticMarkup(<PeopleGroupIcon />),
    "message-square": renderToStaticMarkup(<MessageCircleIcon />),
    "check-circle": renderToStaticMarkup(<CircleCheckIcon />),
    "alert-circle": renderToStaticMarkup(<ToastWarningIcon />),
    "status-done": renderToStaticMarkup(<CircleCheckFilledIcon />),
    "status-active": renderToStaticMarkup(<LoadingCircleIcon />),
    "status-waiting": renderToStaticMarkup(<ToastWarningIcon />),
    "status-failed": renderToStaticMarkup(<CircleXFilledIcon />),
    "status-todo": renderToStaticMarkup(<CircleDashedIcon />),
  });
});

it("the logos the phone host page carries are the ones a view can name here", () => {
  // Regenerate with `pnpm --filter @comma/ui export:view-logos`.
  expect(Object.keys(viewLogos)).toEqual([...VIEW_BRANDS]);
  expect(viewLogos).toEqual(viewLogoMarkup());
});
