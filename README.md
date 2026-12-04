# PillDrops Sandbox Action

Run your tests, an Android emulator or a pull-request preview in an isolated
PillDrops sandbox, from any GitHub workflow. The step fails when your command
fails, and each pull request gets a comment with the result and the preview link.

```yaml
- uses: actions/checkout@v7
- uses: pilldrops-oss/sandbox-action@v1
  with:
    api-key: ${{ secrets.PILLDROPS_API_KEY }}
    run: npm test
```

## Set up in two minutes

1. Create an API key at [pilldrops.com/dashboard#/keys](https://pilldrops.com/dashboard#/keys).
   New accounts start with free credit.
2. In your repository, open **Settings → Secrets and variables → Actions → New repository secret**,
   name it `PILLDROPS_API_KEY` and paste the key.
3. Add one of the workflows below as `.github/workflows/pilldrops.yml`.

## Test on every pull request

The checked-out repo is uploaded and the command runs inside it.

```yaml
name: test
on: pull_request
permissions:
  contents: read
  pull-requests: write   # for the result comment
jobs:
  test:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - uses: pilldrops-oss/sandbox-action@v1
        with:
          api-key: ${{ secrets.PILLDROPS_API_KEY }}
          template: node
          run: npm ci && npm test
```

## Preview every pull request

`serve` starts your app, returns once it is up, and comments the live link on
the pull request. Later pushes update the same comment.

```yaml
name: preview
on: pull_request
permissions:
  contents: read
  pull-requests: write
jobs:
  preview:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - uses: pilldrops-oss/sandbox-action@v1
        with:
          api-key: ${{ secrets.PILLDROPS_API_KEY }}
          template: node
          serve: npm ci && npm start
          port: 3000
          public: true
          timeout: 3600   # the preview stays up for an hour
```

Your app should listen on `$PORT`.

## Test on Android

The `android-headless` template boots an Android 14 emulator with `adb`, so
there is no emulator to install or cache on the runner.

```yaml
- uses: actions/checkout@v7
- uses: pilldrops-oss/sandbox-action@v1
  with:
    api-key: ${{ secrets.PILLDROPS_API_KEY }}
    template: android-headless
    run: |
      adb wait-for-device
      until [ "$(adb shell getprop sys.boot_completed | tr -d '\r')" = 1 ]; do sleep 2; done
      adb install app/build/outputs/apk/debug/app-debug.apk
      adb shell am instrument -w com.example.app.test/androidx.test.runner.AndroidJUnitRunner
```

Use `template: android` to also get a screen you can open in the browser.

## Inputs

| Input | Default | Notes |
|---|---|---|
| `api-key` | | **Required.** Store it as a repository secret. |
| `template` | `base` | For example `node`, `go`, `rust`, `fastapi`, `playwright`, `nextjs`, `postgres`, `android`, `android-headless`. |
| `run` | | Command to run. Its exit code is the step's result. Use `run` or `serve`, not both. |
| `serve` | | Command that starts a server. Needs `port`, and keeps the sandbox running. |
| `port` | | Port to publish. Required with `serve`; with `run` it gives a link for reports. |
| `public` | `false` | `true` lets anyone with the link open the preview. |
| `path` | `.` | File or directory to upload. `none` skips the upload. |
| `dest` | `workspace` | Where the upload lands, relative to the sandbox home. |
| `timeout` | `900` | Sandbox lifetime in seconds. |
| `keep` | `false` | Leave the sandbox running after `run`, for debugging. |
| `comment` | `true` | Comment the result on the pull request. Needs `pull-requests: write`. |
| `github-token` | `github.token` | Token used for that comment. |
| `api-url` | `https://pilldrops.com` | Set it to use your own [self-hosted](https://github.com/pilldrops-oss/pilldrops) server. |

## Outputs

| Output | Notes |
|---|---|
| `sandbox-id` | The sandbox that was created. |
| `preview-url` | Preview link, when a port was published. |
| `exit-code` | Exit code of the command. |

## Good to know

- The sandbox is deleted after `run`, whether the command passed or failed,
  unless you set `keep: true`.
- Pull requests from forks get no secrets, so the step cannot run there.
- Each run writes a pass/fail summary to the workflow's summary page.

## License

MIT
