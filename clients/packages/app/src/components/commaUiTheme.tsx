import { MarkdownStreamDarkContext } from "@comma/ui/components/markdown-stream";
import { useThemeScopeAttributes } from "@comma/ui/components/theme-scope";
import { createContext, useContext, type ReactNode } from "react";

export type CommaUiThemeName = "Light mode" | "Dark mode";

const CommaUiThemeContext = createContext<CommaUiThemeName>("Light mode");

export function CommaUiThemeProvider({
  children,
  theme,
}: {
  children: ReactNode;
  theme: CommaUiThemeName;
}) {
  return (
    <CommaUiThemeContext.Provider value={theme}>
      <MarkdownStreamDarkContext.Provider value={theme === "Dark mode"}>
        {children}
      </MarkdownStreamDarkContext.Provider>
    </CommaUiThemeContext.Provider>
  );
}

/** The scheme drawn here: the region's own (ThemeScope), or the app's. */
export function useCommaUiThemeName(): CommaUiThemeName {
  const appTheme = useContext(CommaUiThemeContext);
  return useThemeScopeAttributes()?.["data-theme"] ?? appTheme;
}
