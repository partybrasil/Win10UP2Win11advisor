# Repository Guidelines

## Project Structure and Module Organization

- `Win10UP2Win11advisor.ps1` is the application entry point. It collects Windows Update events and Panther/Rollback logs, diagnoses upgrade failures, and implements the CLI, WPF GUI, and text and HTML exports. The XAML, HTML, CSS, and JavaScript are embedded in this script.
- `Build-Exe.ps1` packages the script into the checked-in `Win10UP2Win11advisor.exe` using ps2exe. It uses `assets/icon.ico` if that optional file is present.
- `Tests/` contains PowerShell checks and a Node.js browser test. `README.md` documents usage in Spanish.

## Build, Test, and Development Commands

Run these commands from the repository root on Windows.

- `pwsh -File .\Win10UP2Win11advisor.ps1 -ModoUI CLI` starts the console interface. Use `-ModoUI GUI` for WPF. Run the application from an elevated shell to access diagnostic sources.
- `pwsh -File .\Build-Exe.ps1` rebuilds the executable and installs ps2exe if needed.
- `pwsh -STA -File .\Tests\Test-Xaml.ps1` checks WPF markup, background tasks, the error-code catalog, and embedded report data.
- `pwsh -File .\Tests\Test-ReporteHtml.ps1` generates sample reports and checks browser interactions. Install Node.js and Microsoft Edge, or pass `-BrowserPath` to point to a compatible browser.

## Coding Style and Compatibility

Use four spaces for PowerShell indentation and follow the existing Verb-Noun function names, such as `Export-Reportes`. Keep user-facing strings in Spanish and preserve the main script’s UTF-8 BOM for Windows PowerShell 5.1. Write PowerShell compatible with both 5.1 and 7. When adding a helper called by a GUI background task, check that its runspace receives the function and any required variables.

## Testing Guidelines

Follow the `Tests/Test-*.ps1` naming pattern. Use synthetic events and logs for regression cases. Run both test scripts when changing report generation, and verify that full messages and source filenames survive export. Keep diagnostic reads separate from report writes.

## Commits and Pull Requests

Use short, action-oriented Spanish commit summaries. Recent history uses plain subjects and occasional `fix:` prefixes. Describe the behavior change and list the checks run in the PR. Link the relevant issue when available and include screenshots for visible GUI or HTML layout changes.
