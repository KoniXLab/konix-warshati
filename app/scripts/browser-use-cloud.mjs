// Browser Use cloud browser session + session recording download.
// Usage: set BROWSER_USE_API_KEY in app/.env (see .env.example), then:
//   npm run browser-use
import { BrowserUse } from "browser-use-sdk/v4";

const client = new BrowserUse({ apiKey: process.env.BROWSER_USE_API_KEY });
const browser = await client.browsers.create({
  "proxyCountryCode": "us",
  "timeout": 240,
  "browserScreenWidth": 1440,
  "browserScreenHeight": 900,
  "allowResizing": true,
  "enableRecording": true
});
try {
  console.log(browser.cdpUrl);
  console.log(browser.liveUrl);
} finally {
  // Billing runs until the browser stops or its timeout expires.
  await client.browsers.stop(browser.id);
}
// recordingUrl is still null here — the video is stitched after the stop.
// recordingAvailable goes false when one can never appear; without that check
// this loop never ends.
const recordingDeadline = Date.now() + 5 * 60 * 1000;
while (true) {
  const done = await client.browsers.get(browser.id);
  if (done.recordingUrl) { console.log(done.recordingUrl); break; }
  if (!done.recordingAvailable) { console.log("no recording for this session"); break; }
  if (Date.now() >= recordingDeadline) {
    console.log("timed out waiting for recording (5 minutes)");
    break;
  }
  await new Promise((resolve) => setTimeout(resolve, 2000));
}
