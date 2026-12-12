import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import "@comma/ui/styles.css";
import "@comma/ui/console.css";
import { createBftApi } from "./api";
import { App } from "./App";
import { ApiContext } from "./resource";
import "./styles.css";

const root = document.getElementById("root");

if (!root) {
  throw new Error("Root element was not found.");
}

const api = createBftApi();

createRoot(root).render(
  <StrictMode>
    <ApiContext value={api}>
      <App />
    </ApiContext>
  </StrictMode>
);
