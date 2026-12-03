# alphaTab in RiffCapture

The app embeds alphaTab 1.8.4, with local changes to Web Audio and playback range highlighting. The corresponding TypeScript consists of the pinned upstream tree plus the source patch below. Both remain available under MPL-2.0. [Upstream source at 022a45c](https://github.com/CoderLine/alphaTab/tree/022a45c8e42370f9e12e68949d11eada370da83d) · [TypeScript patch](riffcapture.patch) · [License and component notices](../../RiffCapture/Resources/ScoreWeb/NOTICE.txt)

## Review and build the TypeScript

From an upstream checkout, use the absolute path to this project's patch.

```sh
git checkout 022a45c8e42370f9e12e68949d11eada370da83d
git apply /path/to/RiffCapture-iPad/third_party/alphaTab/riffcapture.patch
npm ci
npm run build
```

The source patch makes four changes.

- Pausing a Web Audio buffer source tolerates an `InvalidStateError` from `stop(0)`, then disconnects the source.
- The script processor and AudioWorklet outputs honor the optional `riffloopDestination` audio node and default to the current context's destination.
- An asynchronous AudioWorklet load checks whether its source is still current before connecting it.
- Clearing a playback range resets both selection endpoints. A range with missing layout bounds emits an empty highlight.

## Reproduce the shipped bytes

The distributed file was patched after upstream minification. A fresh TypeScript build can use different minifier names or build metadata. To reproduce the exact file shipped here, use the upstream npm release and the seven byte-level substitutions in the verifier. It checks the package integrity, writes only when a new output path is supplied, and compares the result with the bundled JavaScript. [Official release tarball](https://registry.npmjs.org/@coderline/alphatab/-/alphatab-1.8.4.tgz)

From the RiffCapture-iPad root, run the following commands in a scratch checkout.

```sh
npm pack @coderline/alphatab@1.8.4 --ignore-scripts
python third_party/alphaTab/rebuild.py coderline-alphatab-1.8.4.tgz --output alphaTab.rebuilt.js
```

The SHA-256 of the reproduced file is `793054a4e3c60a297c06198ff4704dae0813830e2f5245c6dd8917b9df233a0d`. The two Bravura web fonts and Sonivox SF3 are byte-for-byte copies from the same release.
