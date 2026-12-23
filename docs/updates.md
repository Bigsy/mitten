# Updating Mitten

Download [Beta 3](https://github.com/Bigsy/mitten/releases/tag/v0.1.0-beta.3) and drag Mitten to Applications. If you installed Beta 1, replace it this way once.

Choose **Mitten → Check for Updates…** for a one-time check. **Automatically Check for Updates** opts into daily checks while Mitten runs. Both use the same feed, including published betas. Save any traffic you need and stop active captures before accepting an update. Sparkle verifies the download and restarts Mitten when you choose to install. Follow any macOS prompts for the network extension.

## Publishing an update

The signed `appcast.xml` on `main` lists the current release. Only the Release app starts Sparkle. Debug builds, previews, the CLI and extension helpers skip it.

1. Increment `CURRENT_PROJECT_VERSION` in both Xcode configurations for every release, including betas. Beta 1 was build 9. Keep the marketing version numeric, e.g. 0.1.0 for v0.1.0-beta.3.
2. Build and sign the complete app, notarize it, staple it and create the final ZIP with Mitten.app at its root. Keep the DMG for manual installation.
3. Run `make build` to resolve Sparkle's tools or pass their bin directory with `--tools`. Use the release Mac with the original Sparkle Keychain account `com.hedworth.Mitten`. Keep a secure backup of that signing key outside the repository.
4. Prepare the feed in a fresh location. For example, from the repository root with the ZIP in DerivedData, run

   ```sh
   python3 Scripts/update_feed.py v0.1.0-beta.3 \
     DerivedData/Mitten-v0.1.0-beta.3-macos-arm64.zip \
     --output DerivedData/appcast.xml
   ```

5. Update the download links in README.md, website/index.html and this guide. Publish that exact ZIP under the matching GitHub release tag. Verify the public download against its checksum before copying the generated XML to the repository root and committing it to main. Editing the XML invalidates its signature.
6. Verify the downloaded feed with `sign_update --account com.hedworth.Mitten --verify appcast.xml`. Test the update from the previous updater-enabled build on a development guest. Check the new build number, restart, extension status and capture. Confirm a second check finds no newer version.
