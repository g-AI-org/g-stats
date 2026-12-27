# Agent workflow

## Visual hardware-in-the-loop testing

After a UI change that needs hands-on review, run `make hil`. It mirrors the current working tree, including uncommitted files, into `.hil/Source`, builds incrementally, and launches the new Debug app from `.hil/Run`.

Both commands build and sign a candidate before stopping the current copy. They verify the running path, PID, and source fingerprint against a receipt written by the app after startup. Run `make hil-status` to check whether the last verified build is still running and matches the working tree.

Use `make hil HIL_PAGE=General` to open a Settings page, or `make hil HIL_PAGE='Compute popup' HIL_EXPECT='Menu bar metric,CPU popup history'` to open the actual menu bar popup and check its controls. After a verified launch, tell the user where to look and invite feedback.

The **Compute popup** opens when you click the Compute menu bar widget. The **Settings window** contains the General and CPU+GPU pages. The **CPU history** is the chart in the CPU tab of the Compute popup.

For source version metadata in local builds, use the sibling `g-ai/versioning` checkout with Node.js. Set `G_AI_VERSIONING_DIR` if the checkout lives elsewhere.

## Updating the installed app

Use `make install-local` to install the current working tree at `/Applications/g-stats.app`, launch it, and register that copy to start at login. Run it as the logged-in user with full Xcode and write access to `/Applications`. macOS may ask you to approve the login item under **System Settings → General → Login Items & Extensions**. Use `make hil` for temporary previews.
