// Safari runs this on the page before the Comma share sheet opens (NSExtensionJavaScriptPreprocessingFile). It reads
// what the sheet previews and sends: the address, the title and description, the page's image, the selection, and the
// page's own text (sent as a file, never in the message). Nothing is changed on the page; the text is read from a copy.
// The sheet caps them again (SharePayload).
function meta(selectors) {
  for (const selector of selectors) {
    const node = document.querySelector(selector);
    const value = node && node.getAttribute("content");
    if (value && value.trim()) return value.trim();
  }
  return "";
}

function absolute(value) {
  if (!value) return "";
  try {
    const url = new URL(value, document.baseURI);
    return url.protocol === "https:" || url.protocol === "http:" ? url.href : "";
  } catch {
    return "";
  }
}

function collapse(value, limit) {
  const text = (value || "").replace(/\s+/g, " ").trim();
  return text.length > limit ? text.slice(0, limit) : text;
}

function pageText() {
  // The page's own text: its article or main part, else the body, without navigation, chrome, scripts and forms.
  const root =
    document.querySelector("article") ||
    document.querySelector("main") ||
    document.querySelector('[role="main"]') ||
    document.body;
  if (!root) return "";
  const copy = root.cloneNode(true);
  const noise = copy.querySelectorAll(
    'nav, header, footer, aside, script, style, noscript, template, form, svg, iframe, [aria-hidden="true"]'
  );
  for (const node of noise) node.remove();
  return copy.textContent || "";
}

const SharePageExtractor = function () {};

SharePageExtractor.prototype = {
  run: function (args) {
    let selection = "";
    try {
      selection = String(window.getSelection ? window.getSelection() : "").trim();
    } catch {
      // Ignore frames where selection access is restricted.
    }
    if (selection.length > 4000) selection = selection.slice(0, 4000);
    args.completionFunction({
      url: document.URL,
      title: collapse(
        meta(['meta[property="og:title"]', 'meta[name="twitter:title"]']) ||
          document.title,
        300
      ),
      description: collapse(
        meta(['meta[property="og:description"]', 'meta[name="description"]']),
        600
      ),
      imageURL: absolute(
        meta([
          'meta[property="og:image"]',
          'meta[property="og:image:url"]',
          'meta[name="twitter:image"]',
        ])
      ),
      selection: selection,
      pageText: collapse(pageText(), 6000),
    });
  },
  finalize: function () {},
};

// oxlint-disable-next-line no-unused-vars
var ExtensionPreprocessingJS = new SharePageExtractor();
