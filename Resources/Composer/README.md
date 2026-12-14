# Composer

The compose window's editor page.

- `squire.js`: [Squire](https://github.com/fastmail/Squire) 2.4.11 by Fastmail, MIT licence (`LICENSE-squire.txt`). The unmodified `dist/squire.js` from the `squire-rte` npm package.
- `composer.html`: the page. Its Content-Security-Policy allows no scripts, so nothing in pasted or quoted HTML can run.
- `composer.js`: the bridge between Squire and the app.

Both scripts are injected by the app as user scripts in their own content world, so the page's CSP doesn't apply to them and page content can't reach them.

To update Squire, fetch the new `squire-rte` tarball from npm, read `dist/squire.js`, replace the file here and update the version above.
