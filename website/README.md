# Mitten website

Open [index.html](index.html) directly. The site uses static HTML, CSS, and JavaScript with local images and fonts. It needs no build step or server.

The page starts in dark mode. Use the sun or moon in the header to change themes. The browser remembers the choice when local storage is available. The sample inspector stays dark in both themes.

## Demo

The 15 fictional exchanges in [demo.js](demo.js) include the failing Parcel order from [PreviewFixture.swift](../Mitten/UI/PreviewFixture.swift). Only the order quantity is editable. Resending simulates a local response and keeps the latest retry. Reset or reload to clear notes, restore the three example presets and return to the original order.

[filters.js](filters.js) implements the sample's search syntax and quick filters. The controls follow [TrafficQuery](../Mitten/Model/TrafficQuery.swift) and [TrafficQuickFilter](../Mitten/Model/TrafficQuickFilter.swift). The web demo uses the sample's ASCII hosts and explicit protocols. It shows a WebSocket handshake only. Filter names and notes stay in memory. The Mac app also supports saving filters across sessions and transferring them as JSON.

To check the interaction after editing, try these steps on a phone and a wide screen.

1. Choose **HTTPS** and **JSON**. The query should read `protocol:https type:json`. Choose **All** to clear only the protocol. Click **JSON** again to clear the type. Toggle **Hide System Traffic** and check that only the System request disappears.
2. Open the bookmark beside the search field and choose **Failed orders**. Search for `header:x-parcel-validation body:"must be positive"` and save it under a new name. Clear the field, reapply your filter, then delete the preset. Try the **?** examples and Escape.
3. Sort by time, check headers and hex, then add a note to the 422 order. Choose **Edit & Resend**. Retry with zero, then a positive integer. The comparison should show the original 422 and a 201. Switch to **Show request** and check the quantity.
4. Select another request, then reselect the replay. Try an unmatched filter, clear it and reset. Check that the original rows return without notes or replays.
5. Follow **Try this filter in the demo** in the CLI section and check that the search field contains `method:POST status:4xx`.

## Automated checks

From the repository root, run `node --test Tests/website-filters.test.js` with Node 20 or newer. The website workflow runs this test before packaging.

The optional [browser smoke test](../Tests/website-demo.cjs) runs in headless Chromium and WebKit at 390 and 1280 pixels. It opens the local page and blocks external requests. To install Playwright in a temporary directory and run it, use the following commands.

```sh
tools=$(mktemp -d)
npm install --prefix "$tools" playwright@1.58.2
"$tools/node_modules/.bin/playwright" install chromium webkit
NODE_PATH="$tools/node_modules" node Tests/website-demo.cjs
```

Pass a staged `index.html` path as the final argument to test the packaged files.

## Release checklist

- Check the feature list, CLI status, system requirements and privacy wording against the release build and [README](../README.md).
- **Download for Mac** and the FAQ link to the current beta on GitHub. For each release, update both links, the beta label, the expected release in Tests/website-demo.cjs and the root README download link. Test both links while signed out and verify the DMG and ZIP against their SHA-256 checksums.
- Keep the demo available alongside the download. Check the 1200 × 630 social preview in assets/social.png against the current page. Publish only the site files and assets after the owner approves launch.

## GitHub Pages

The [live website](https://mitten.top/) uses GitHub Pages. The [Mitten website workflow](../.github/workflows/website.yml) runs manually. A normal push never deploys the site. GitHub Pages settings define the custom domain and enforce HTTPS. Keep the apex and www DNS records pointed directly at GitHub Pages.

- **Review a build.** In Actions → Mitten website → Run workflow, leave the publish box unchecked. Download the `github-pages` artifact and extract its `artifact.tar` to preview the site. When adding files, update the public file list in the workflow.
- **Publish at launch.** Set Settings → Pages → Source to **GitHub Actions**. Run the workflow on `main` with **Publish the website publicly on GitHub Pages** checked. The deployment job links to the published site.

## Art and type

The website and the app’s [SleepingKitten asset](../Mitten/Assets.xcassets/SleepingKitten.imageset/kitten.png) share the same sleeping kitten. The site uses lossless WebP and the app uses a transparent PNG. The mitten mark, yarn and accents are SVG. [Bricolage Grotesque](https://fontsource.org/fonts/bricolage-grotesque) and [DM Sans](https://fontsource.org/fonts/dm-sans) use the local Fontsource Latin variable files with their licenses in [assets](assets/).

The built-in image generation tool used [the original kitten](../Artwork/mitten-kitten.png) as the reference for [assets/kitten.webp](assets/kitten.webp). The transparent result was encoded as WebP. To make another pose, keep the same reference and adjust this prompt.

> Use case: illustration-story
> Asset type: isolated transparent landing page mascot, to be layered over the top edge of a software window.
> Input image 1 is the definitive character and art style reference. Draw this SAME adorable, inquisitive tuxedo kitten peeking over an invisible horizontal ledge, its two vivid tangerine orange knitted mittens curled over the ledge, with mitten tips dangling down towards the ground. Head very slightly tilted, pupils looking down and to our left, sweet little smile. Mittens a little separated, below the cheeks, ribbed cuffs at top of each glove, behind them the chest ends horizontally at the invisible ledge. Only the two round orange mittens extend below this line. Keep the same large kitten head proportions, cream whiskers, white blaze and muzzle, expressive black eyes with cream highlights, pointed ears and tufts. Precisely match the gorgeous very simple flat cut-paper shapes, warm near-black, cream, saturated orange, fine paper grain, minimal shading and no line art of the reference. Just head and two mitten paws. No visible ledge or objects, no body or legs, no background or text, no shadow or sticker outlines. Full ears and paws in frame, tight composition, on real transparency.
