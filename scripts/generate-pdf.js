// Render report_print.html to Altexera_Security_Audit.pdf with a headless Chromium browser.
// Uses Microsoft Edge or Google Chrome, whichever is installed.
const { spawnSync } = require("child_process");
const fs = require("fs");
const path = require("path");

const root = path.resolve(__dirname, "..");
const source = path.join(root, "report_print.html");
const output = path.join(root, "Altexera_Security_Audit.pdf");

const candidates = {
  win32: [
    "C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe",
    "C:\\Program Files\\Microsoft\\Edge\\Application\\msedge.exe",
    "C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe",
    "C:\\Program Files (x86)\\Google\\Chrome\\Application\\chrome.exe",
  ],
  darwin: [
    "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
  ],
  linux: ["microsoft-edge", "google-chrome", "chromium", "chromium-browser"],
};

const platform = process.platform;
const browser = (candidates[platform] || []).find((candidate) => {
  try {
    fs.accessSync(candidate, fs.constants.X_OK);
    return true;
  } catch {
    return false;
  }
});

if (!browser) {
  console.error("No Edge or Chrome binary found. Install one and rerun `npm run pdf`.");
  process.exit(1);
}

const sourceUrl = `file:///${source.replace(/\\/g, "/")}`;
const result = spawnSync(
  browser,
  [
    "--headless=new",
    "--disable-gpu",
    "--no-pdf-header-footer",
    `--print-to-pdf=${output}`,
    sourceUrl,
  ],
  { stdio: "inherit" }
);

if (result.status !== 0 || !fs.existsSync(output)) {
  console.error("PDF generation failed.");
  process.exit(result.status || 1);
}

const size = fs.statSync(output).size;
console.log(`Wrote ${path.relative(root, output)} (${(size / 1024 / 1024).toFixed(2)} MB)`);
