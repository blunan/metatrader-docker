---
description: Work in MetaTrader 5 and MetaEditor through the browser desktop, with clipboard, sound, memory sizing and Python through the MetaTrader5 package.
---

# Using MetaTrader

Work in MetaTrader and MetaEditor through the browser desktop, and optionally run Python against the terminal.

## Desktop, clipboard and sound

- **Clipboard:** Bidirectional synchronization (browser requests permission on first use).
- **Sound:** MetaTrader audio events (order fills, alerts, backtest completion) stream to the browser. Toggle audio with the speaker icon in the sidebar. Browsers play sound only after you click the page once.
- **Sidebar:** Toggle with `Ctrl+Shift+M`. Hosts the file manager panel when file transfers are enabled.
- **Keyboard shortcuts:**
    - Windows and Linux browsers intercept `Ctrl+N`, `Ctrl+T`, `Ctrl+W`, and `F11`. macOS passes these shortcuts through because it uses `Cmd` for browser navigation.

## MetaEditor and trading protections

- **MetaEditor:** Launch via `F4`, MetaTrader's *IDE* button, or the desktop right-click menu.
- **MQL Wizard:** The first wizard step does not capture mouse input under Wine; navigate using arrow keys, `Tab`, and `Enter`.
- **Algo Trading state:** Manual account switches automatically disable Algo Trading if the recommended protections in [quick start step 6](quick-start.md#6-set-up-metatrader) are enabled.
- **Saving work:** Always save changes in MetaEditor before stopping the container. Container shutdown signals MetaTrader to save and exit, but does not prompt MetaEditor.

## HTML panes and memory

- **WebView2 HTML panes:** Help (`F1`), Market, Signals, Mailbox, and MetaEditor Welcome tabs render through Microsoft Edge WebView2.
    - These panes increase memory footprint. Market alone can push usage toward 4 GB.
    - If the container hits its memory limit, the background OOM helper prioritizes stopping Edge renderer processes over MetaTrader. If a pane goes blank, close and reopen it.
    - For regular browsing of Market or Help, set `mem_limit: 6g` (`--memory 6g`).
    - The MQL5 reference is also available online at <https://www.mql5.com/en/docs>.
- **Typical memory footprint:** about 0.5 GB on the desktop image and 0.4 GB on the headless image with one EA on four charts, more with each chart, symbol and EA; about 2.4 GB during backtests; up to 4 GB with HTML panes open.

### Small servers { #small-servers }

One account runs on a 2 GB server. Give the container 1.5 GB, which leaves about 0.5 GB for the system and Docker, and one CPU. In `compose.yaml`, replace `shm_size` and `mem_limit` with:

```yaml
    shm_size: 512m
    mem_limit: 1536m
    cpus: 1
```

These limits ran for 72 hours on build `2026.12.6` (MetaTrader 5 build 6363), both images at once, each logged in to a demo account with one EA on four charts, `MT_HEALTH=trading`, no swap, the browser closed and no HTML pane open:

| | Desktop image | Headless image |
|---|---|---|
| Memory in use, mean (as `docker stats` shows it) | 472 MiB | 376 MiB |
| Memory, peak with file cache | 1012 MiB (66% of the limit) | 858 MiB (56% of the limit) |
| CPU, mean / busiest 10 minutes (share of one CPU) | 30% / 56% | 28% / 58% |
| OOM kills, restarts, unhealthy samples (every 10 minutes) | None | None |

- **Peaks follow reconnects:** memory peaked after the broker dropped the connection and MetaTrader reconnected, mostly in file cache that the kernel frees before it stops a process. Seven drops in 72 hours all came back within 8 minutes, inside `MT_HEALTH`'s 10 minutes.
- **The headless image leaves the most room:** about 100 MiB less, with nothing listening (see [Lockdown](operations.md#lockdown)).
- **Doesn't fit in 1.5 GB:**
    - **HTML panes:** Market alone can push usage toward 4 GB. At the limit, the OOM helper stops Edge's processes first, and the pane goes blank.
    - **Backtests:** about 2.4 GB. Run Strategy Tester on another machine, or raise `mem_limit` while you backtest.
- **Not measured:** Python (`MT_PYTHON=true`), more EAs or symbols, and the desktop streamed to an open browser tab, which adds CPU. After adding any of them, watch `docker stats metatrader-docker` for a day.

## Python

Setting `MT_PYTHON=true` (see [Folders and settings](settings.md#the-main-settings)) installs Windows Python 3.14 and the verified [`MetaTrader5` package](https://www.mql5.com/en/docs/python_metatrader5) (plus `numpy`) into `/config` (~130 MB, takes <1 min). The installer Authenticode signature and wheel SHA-256 hashes are verified before installation. MetaTrader and MetaEditor automatically configure the interpreter path under **Tools** > **Options** > **Compilers**.

- **Running scripts on charts:** Drag or double-click `.py` files located in `MQL5/Scripts` or `/mql5/Scripts` (**Scripts** > **Mounted** in the Navigator). Console output appears in the Toolbox *Experts* tab.
- **Permissions:** Python scripts execute natively under Wine with full access to container files and network. Standard MQL5 sandbox limits (**Allow DLL imports**, **WebRequest** whitelist) do not apply.
- **IPC connection:** `MetaTrader5.initialize()` connects over local IPC once MetaTrader has logged into an account. Calling it before initial login returns `(-10005, 'IPC timeout')`.
- **Algo trading flag:** When **Disable algorithmic trading via external Python API** is enabled ([quick start step 6](quick-start.md#6-set-up-metatrader)), scripts can read market and account data, but `order_send` fails with `10027` (*AutoTrading disabled by client*). Uncheck this option and enable **Allow algorithmic trading** to permit orders.
- **Container CLI (`docker exec`):**

    ```sh
    docker exec -u abc metatrader-docker wine python -c "import MetaTrader5 as mt5; print(mt5.initialize(), mt5.version()); mt5.shutdown()"
    docker exec -u abc metatrader-docker wine python -m pip install --only-binary=:all: pandas
    ```

- **Upgrades:** Newer image releases automatically upgrade Python or dependency wheels in `/config`. Reverting to an earlier image preserves newer Python versions and restores older pinned wheels.
- **Installation failures:** If Python provisioning fails during initial setup, setup pauses with an error dialog and retries every 60s. On existing setups, MetaTrader still launches and displays a persistent desktop notification.
- **Disabling:** Setting `MT_PYTHON=false` leaves existing Python files in `/config` but halts automatic upgrades.
