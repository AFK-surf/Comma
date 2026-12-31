import { useMemo } from "react";
import { render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, onTestFinished, vi } from "vitest";
import {
  formatNumber,
  initializeCommaI18n,
  legacyCommaLocaleStorageKey,
  messages,
  readLegacyCommaLocalePreference,
  resolveLocale,
  resolveLocalePreference,
  taskActivityLabel,
} from "../index";
import { CommaI18nProvider, useCommaI18n, useCommaMessages } from "../react";

function LocaleProbe() {
  const { locale, localePreference, setLocalePreference } = useCommaI18n();
  const localizedMessages = useCommaMessages();
  return (
    <>
      <span>
        {locale}:{localePreference}:{localizedMessages.nav_settings()}
      </span>
      <button onClick={() => setLocalePreference("zh-CN")} type="button">
        中文
      </button>
    </>
  );
}

afterEach(() => {
  initializeCommaI18n(["en"]);
  localStorage.clear();
});

describe("resolveLocale", () => {
  it.each(["zh-CN", "zh-SG-x-test", "zh-Hans-CN"])(
    "maps %s to Simplified Chinese",
    (language) => {
      expect(resolveLocale([language])).toBe("zh-CN");
    }
  );

  it.each(["zh-TW", "zh-HK", "zh-Hant", "fr-FR", "ja-JP"])(
    "falls back to English for %s",
    (language) => {
      expect(resolveLocale([language])).toBe("en");
    }
  );

  it.each([
    ["uses the first supported browser preference", ["fr-FR", "zh-SG", "en-US"]],
    ["continues after an unsupported Chinese preference", ["zh-TW", "zh-CN", "en-US"]],
  ])("%s", (_name, languages) => {
    expect(resolveLocale(languages)).toBe("zh-CN");
  });
});

describe("initializeCommaI18n", () => {
  it.each(
    [
      {
        name: "sets the generated message locale and document language",
        language: "zh-CN",
        expected: "zh-CN",
        inbox: "收件箱",
      },
      {
        name: "uses English for an unsupported browser language",
        language: "fr-FR",
        expected: "en",
        inbox: "Inbox",
      },
    ].map((row) => [row.name, row] as [string, typeof row])
  )("%s", (_name, { language, expected, inbox }) => {
    expect(initializeCommaI18n([language])).toBe(expected);
    expect(document.documentElement.lang).toBe(expected);
    expect(messages.nav_inbox()).toBe(inbox);
  });

  it("leaves an unchanged document language untouched", () => {
    initializeCommaI18n(["zh-CN"]);
    const writes: MutationRecord[] = [];
    const observer = new MutationObserver((records) => writes.push(...records));
    observer.observe(document.documentElement, { attributeFilter: ["lang"] });
    initializeCommaI18n(["zh-CN"]);
    writes.push(...observer.takeRecords());
    observer.disconnect();
    expect(writes).toHaveLength(0);
  });

  it("keeps the page's own document language when asked to", () => {
    document.documentElement.lang = "ja";
    expect(initializeCommaI18n(["en"], { documentLanguage: false })).toBe("en");
    expect(document.documentElement.lang).toBe("ja");
    expect(messages.nav_inbox()).toBe("Inbox");
    render(
      <CommaI18nProvider documentLanguage={false} locale="zh-CN">
        <LocaleProbe />
      </CommaI18nProvider>
    );
    expect(screen.getByText(/^zh-CN:/)).toBeTruthy();
    expect(document.documentElement.lang).toBe("ja");
  });

  it("formats count-sensitive messages in both locales", () => {
    initializeCommaI18n(["en"]);
    expect(messages.tasks_filter_task_count({ count: 1, formattedCount: "1" })).toBe(
      "1 task"
    );
    expect(messages.tasks_filter_task_count({ count: 2, formattedCount: "2" })).toBe(
      "2 tasks"
    );
    expect(
      messages.tasks_filter_task_count({
        count: 10_000,
        formattedCount: formatNumber(10_000, "en"),
      })
    ).toBe("10,000 tasks");

    initializeCommaI18n(["zh-CN"]);
    expect(messages.tasks_filter_task_count({ count: 1, formattedCount: "1" })).toBe(
      "1 个任务"
    );
    expect(messages.tasks_filter_task_count({ count: 2, formattedCount: "2" })).toBe(
      "2 个任务"
    );
    expect(
      messages.tasks_filter_task_count({
        count: 10_000,
        formattedCount: formatNumber(10_000, "zh-CN"),
      })
    ).toBe("10,000 个任务");
  });

  it("localizes known task activity phases without exposing raw enums", () => {
    expect(taskActivityLabel("thinking", "zh-CN")).toBe("思考中");
    expect(taskActivityLabel("future_phase", "zh-CN")).toBe("状态未知");
    expect(taskActivityLabel("idle", "zh-CN")).toBeUndefined();
  });
});

describe("locale preferences", () => {
  it("reads an explicit locale from the legacy migration key", () => {
    expect(readLegacyCommaLocalePreference()).toBe("system");

    localStorage.setItem(legacyCommaLocaleStorageKey, "zh-CN");
    expect(readLegacyCommaLocalePreference()).toBe("zh-CN");
    expect(resolveLocalePreference("zh-CN")).toBe("zh-CN");
  });

  it("ignores an unsupported stored locale", () => {
    localStorage.setItem(legacyCommaLocaleStorageKey, "fr");
    expect(readLegacyCommaLocalePreference()).toBe("system");
  });
});

describe("CommaI18nProvider", () => {
  it("changes the message reference only when the active locale changes", () => {
    onTestFinished(() => {
      initializeCommaI18n(["en"]);
    });
    const seen: (typeof messages)[] = [];
    const labels: string[] = [];
    function Probe() {
      const m = useCommaMessages();
      seen.push(m);
      const label = useMemo(() => {
        const text = m.nav_settings();
        labels.push(text);
        return text;
      }, [m]);
      return <span>{label}</span>;
    }
    const view = render(
      <CommaI18nProvider locale="en">
        <Probe />
      </CommaI18nProvider>
    );
    const switchLocale = (locale: "en" | "zh-CN") =>
      view.rerender(
        <CommaI18nProvider locale={locale}>
          <Probe />
        </CommaI18nProvider>
      );
    const english = seen.at(-1);
    switchLocale("en");
    expect(seen.at(-1)).toBe(english);
    switchLocale("zh-CN");
    expect(seen.at(-1)).not.toBe(english);
    expect(screen.getByText("设置")).toBeTruthy();
    switchLocale("en");
    expect(seen.at(-1)).toBe(english);
    expect(labels).toEqual(["Settings", "设置", "Settings"]);
  });

  it("owns the generated locale for standalone renderer roots", () => {
    render(
      <CommaI18nProvider locale="zh-CN">
        <LocaleProbe />
      </CommaI18nProvider>
    );

    expect(screen.getByText("zh-CN:zh-CN:设置")).toBeTruthy();
    expect(document.documentElement.lang).toBe("zh-CN");
  });

  it("updates the generated locale when the renderer locale changes", () => {
    const view = render(
      <CommaI18nProvider locale="en">
        <LocaleProbe />
      </CommaI18nProvider>
    );
    expect(screen.getByText("en:en:Settings")).toBeTruthy();

    view.rerender(
      <CommaI18nProvider locale="zh-CN">
        <LocaleProbe />
      </CommaI18nProvider>
    );

    expect(screen.getByText("zh-CN:zh-CN:设置")).toBeTruthy();
    expect(document.documentElement.lang).toBe("zh-CN");
  });

  it("keeps message consumers still when only the change callback is new, and calls the latest one", () => {
    let renders = 0;
    let setPreference: ((preference: "zh-CN") => void) | undefined;
    function MessagesConsumer() {
      setPreference = useCommaI18n().setLocalePreference;
      useCommaMessages();
      renders += 1;
      return null;
    }
    // The same element on every render, as a provider's own children are.
    const consumer = <MessagesConsumer />;
    const first = vi.fn();
    const latest = vi.fn();
    const view = render(
      <CommaI18nProvider localePreference="en" onLocalePreferenceChange={first}>
        {consumer}
      </CommaI18nProvider>
    );

    view.rerender(
      <CommaI18nProvider localePreference="en" onLocalePreferenceChange={latest}>
        {consumer}
      </CommaI18nProvider>
    );
    expect(renders).toBe(1);

    setPreference!("zh-CN");
    expect(first).not.toHaveBeenCalled();
    expect(latest).toHaveBeenCalledWith("zh-CN");
  });

  it("updates an uncontrolled renderer locale in memory", async () => {
    render(
      <CommaI18nProvider>
        <LocaleProbe />
      </CommaI18nProvider>
    );

    expect(screen.getByText("en:system:Settings")).toBeTruthy();
    screen.getByRole("button", { name: "中文" }).click();

    expect(await screen.findByText("zh-CN:zh-CN:设置")).toBeTruthy();
    expect(localStorage.getItem(legacyCommaLocaleStorageKey)).toBeNull();
    expect(document.documentElement.lang).toBe("zh-CN");
  });
});
