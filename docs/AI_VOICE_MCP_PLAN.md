# RustDesk AI 語音操控與內建 MCP 擴充規劃書

> **專案位置**：`d:\GitHub\rustdesk`（Fork：`https://github.com/kevintsai1202/rustdesk`，上游：`rustdesk/rustdesk` master，`c3ba6f9b8`，2026-12-28）

---

## 1. 現況盤點：上游 master 已有官方 MCP 基礎設施

官方 MCP 在 2026-12-24 合併進 master（`6fe8bfa69`），**還沒有出現在任何正式版或 nightly**（1.5.5 發布於 12-08，nightly 停在 12-12）。`Cargo.toml` 雖寫 1.5.5，本 fork 實際是 1.5.5 之後約 100 個 commit 的 master。因此要用 MCP 必須自行編譯，或等下一個正式版。我們不需要從零重造輪子，可以直接在官方模組上擴充：

| 既有官方檔案 | 已具備能力 |
| :--- | :--- |
| [src/flutter_mcp.rs](../src/flutter_mcp.rs)（1,538 行） | 完整的底層輸入所有權交接（`ConnectionInput`、`InputOwner`、`grant_id`、`human_epoch`）、真人接管自動取消 Agent 權限、遠端截圖佇列（`ScreenshotResponse`）、原生鍵鼠與剪貼簿注入（`send_agent_key`） |
| [src/mcp_stdio.rs](../src/mcp_stdio.rs)（348 行） | `rustdesk --mcp` stdio 中繼器，透過本機具名管線（Named Pipe / IPC）與執行中的 RustDesk 主視窗通訊，**不開網路埠**，具 Windows Session 權限驗證 |
| [flutter/lib/mcp/](../flutter/lib/mcp/mcp_dispatcher.dart)（8 個 Dart 檔） | `McpDispatcher`、`McpManager`、`McpBackend`、`McpDisplay`、`McpImage`、`McpInput`、`McpRemoteWindow` — 已提供 `list_sessions`、`connect`、`screenshot`、`mouse`、`scroll`、`type`、`paste`、`key` 等完整 MCP Tools |

> [!IMPORTANT]
> **這代表我們的工程量大幅縮小、且未來極易同步上游更新！**
> 我們不需要去改寫 RustDesk 複雜的視訊解碼或 Protobuf 連線層，只需要**直接複用 `McpBackend` 與 `flutter_mcp.rs`**（內建 AI 呼叫 `McpBackend`；`McpDispatcher` 只服務外部 MCP Client），專心補齊 RustDesk 目前缺少的「**內建 AI 語音操控 + OpenAI-compatible 引擎 + 安全審批 UX**」。

---

## 2. 系統目標與核心能力

只安裝一套改造版 RustDesk，同時達成兩種操控方式：

1. **對內（內建 AI 語音／文字操控）**：在 RustDesk 遠端桌面視窗內，按快捷鍵喚出懸浮指令列，直接**用講的或打字**操控遠端電腦（支援 Muse AI、OpenAI、DeepSeek、Ollama 等 OpenAI-compatible 視覺模型，與 Groq / 本機 Whisper 語音轉文字）。
2. **對外（外部 Agent MCP 操控）**：延續並強化官方 `rustdesk --mcp`，讓 Claude Code、Cursor、Antigravity 等外部 Agent 直接控制已連線的遠端桌面，並在 Phase 4 評估共用高風險動作審批與特寫截圖能力（官方工具目前沒有風險欄位，需另行設計，見 4.4）。

---

## 3. 系統架構

### 3.1 視窗邊界（設計前提）

RustDesk 桌面版的主視窗與遠端視窗是不同的 Flutter 引擎，**不能共用 Dart 物件**。`RustDeskMcpBackend` 是主視窗 `McpServerManager` 的私有物件，而且只有啟用 MCP Server 時才會建立。因此：

* **Agent Loop、模型連線、API Key 與安全閘門都在主視窗執行**，直接呼叫 `McpBackend`。
* **遠端視窗只負責 UI**（指令列、審批彈窗、狀態顯示），透過 `DesktopMultiWindow` 訊息與主視窗溝通。
* 內建 AI 與外部 MCP **共用同一個 backend 實例**。不可另建第二個，否則兩邊的控制權紀錄會分岔，「Take over」也通知不到內建 AI。
* backend 的生命週期要與 MCP 監聽分開：「內建 AI」或「MCP Server」任一啟用就建立，兩者都關閉才釋放；啟用內建 AI 不會開啟 MCP 監聽。
* 遠端視窗的 `mcpWindowActive` 目前只看 MCP Server 選項，內建 AI 啟用時也要成立，控制權橫幅才會出現。

### 3.2 架構圖

```mermaid
flowchart TD
    subgraph Remote["遠端視窗（只有 UI）"]
        Bar["指令列 AiCommandBar（文字 / 語音 / Stop）"]
        Approval["審批彈窗 AiApprovalDialog"]
        Banner["官方控制權橫幅（Take over）"]
    end

    subgraph Main["主視窗"]
        Host["AI 任務管理（新增）"]
        STT["語音轉文字"]
        Loop["Agent Loop"]
        LLM["OpenAI-compatible Client"]
        Policy["安全閘門（模型 effect + 本機規則）"]
        Dispatcher["McpDispatcher（官方）"]
        Backend["RustDeskMcpBackend（官方，單一實例）"]
    end

    Native["InputOwner / grant（src/flutter_mcp.rs）"]
    Stdio["rustdesk --mcp"]
    ExtAgent["外部 Agent"]

    Bar <-->|視窗間訊息| Host
    Host --> STT --> Loop
    Host --> Loop
    Loop <--> LLM
    Loop --> Policy
    Policy <-->|視窗間訊息| Approval
    Policy --> Backend
    Banner -->|Take over| Backend
    ExtAgent <--> Stdio <--> Dispatcher --> Backend
    Backend --> Native
```

外部 Agent 目前**不經過**安全閘門，是否納入列為 Phase 4 的設計項目。

### 3.3 單一任務流程

1. 使用者在指令列送出指令。
2. 主視窗確認工作階段可用，呼叫 `requestControl`，由使用者在官方對話框同意。沒有控制權時，截圖與輸入都會被官方層拒絕。
3. 截圖 → 模型 → 驗證整批動作 → 安全閘門 → 執行 → 等待畫面更新 → 再截圖。
4. 任務完成、停止、失敗或逾時，**一律呼叫 `releaseControl`** 把控制權還給使用者。

同一個工作階段同時只能有一個控制者。外部 MCP 正在控制時，內建 AI 要顯示「使用中」並拒絕啟動，反之亦然。

---

## 4. 模組設計細節（低耦合、好追上游）

為了讓日後 `git merge upstream/master` 幾乎零衝突，**所有新功能集中在獨立目錄 `flutter/lib/ai/`**，只對官方檔案做極少數掛鉤（Hook）：

### 4.1 內建 AI Agent 引擎（`flutter/lib/ai/`）

**`ai_provider.dart`**：OpenAI-compatible `/chat/completions` 客戶端（`tool_calls` + `image_url`）。

* 只接受支援圖片輸入與 tool calling 的模型。
* 每輪只執行一個 tool call：請求帶 `parallel_tool_calls: false`；模型仍送出多個時，其餘的逐一回覆「未執行」，不可靜默丟棄。
* 回應固定以 UTF-8 解碼，不依賴伺服器標示的編碼。
* SSE 串流不列入 MVP。

| Provider | Base URL | 預設模型 | 狀態 |
| :--- | :--- | :--- | :--- |
| Muse | `https://api.meta.ai/v1` | `muse-ember-1.1` | 網址已對照官方文件；模型 ID 只在第三方目錄查到，待以 `/v1/models` 確認 |
| OpenAI | `https://api.openai.com/v1` | `gpt-4o` | 待確認是否改用較新模型 |
| DeepSeek | `https://api.deepseek.com` | `deepseek-flash` | 官方視覺指南使用此 ID；取代原本的 `deepseek-chat` |
| Ollama | `http://127.0.0.1:11434/v1` | `qwen3-vl:2b-instruct` | 待實測 |

**`ai_agent_loop.dart`**：

* 按鍵與滑鼠名稱必須符合 `McpBackend`：修飾鍵只能是 `ctrl`、`alt`、`shift`、`command`；右鍵使用動作 `right_click`。名稱錯誤時官方層不會報錯，因此要有測試把關。
* **批次驗證**：整批動作全數合法才執行。
* **特寫（`zoom`）**：每任務最多 3 次，座標自動換算回全螢幕。特寫中連續兩次送出無效計畫（包含多步驟）時退回全螢幕，不中止任務。
* **動作後等待**：預設 800 毫秒再截圖，避免拍到舊畫面。
* **圖片處理**：讀取尺寸只解析 PNG 標頭；解碼、裁切與縮圖不可在 UI 執行緒進行；上傳前長邊縮至 1920 像素以內，特寫從原始截圖裁切。
* **上限**：每任務最多 20 輪；連續 3 輪送出相同動作且畫面沒有變化時暫停。
* **控制權綁定**：任務只在開始時取得的那次授權內有效，授權改變就結束，不可沿用之後的新授權。
* tool call ID 只要求同一則回覆內不重複，不同輪可以重複（部分服務每輪都用 `call_0`）。
* 支援動作：移動、點擊、雙擊、右鍵、拖曳、捲動、輸入、貼上、按鍵（含 F1–F12 與單按 Win）、等待。貼上會覆蓋遠端剪貼簿。
* **畫面比對**：全畫面超過 2%，或動作位置附近超過 10% 的像素不同，視為畫面已改變；用於重複偵測與審批後確認。

**`ai_stt.dart`**：把 WAV 送到本機 `whisper-server` 或 Groq Whisper `whisper-large-v3-turbo`。雲端辨識必須明確選用，不可在本機失敗時自動切換。麥克風錄音是另一項工作，尚未實作，錄音套件在 Phase 3 選定。

**`ai_safety.dart`**：動作驗證與安全閘門，規則見 5.2。

### 4.2 Flutter UI 介面（`flutter/lib/ai/ui/`）
* **懸浮指令列（`ai_command_bar.dart`）**：掛載於遠端桌面視窗（`flutter/lib/desktop/pages/remote_page.dart`），支援可自訂的快捷鍵開關（暫定 `Ctrl + Shift + Space`；不用 `Ctrl + Space`，因為它常是 Windows 中文輸入法的切換鍵）、打字輸入、麥克風收音波形、即時狀態文字與紅色 **Stop** 按鈕。
* **審批彈窗（`ai_approval_dialog.dart`）**：顯示目標截圖、點擊位置，以及將送出的文字與按鍵（換行要明確標示）。`Esc` 拒絕並中止整批動作；沿用官方 `mcpApprovalDelay`，彈窗出現 1 秒內不接受允許，避免誤按。
* **設定頁（`ai_settings_section.dart`）**：掛入既有設定頁，配置 Provider、API Key（儲存方式見 5.4）、模型名稱、語音引擎（本機 Whisper / Groq Whisper）、與審批層級。

### 4.3 需要改動的官方檔案

| 檔案 | 改動 |
| :--- | :--- |
| `flutter/lib/mcp/mcp_manager.dart` | backend 生命週期與 MCP 監聽分開，提供內建 AI 使用 |
| `flutter/lib/desktop/pages/desktop_home_page.dart` | 接收遠端視窗送來的 AI 訊息 |
| `flutter/lib/desktop/pages/remote_page.dart`、`remote_tab_page.dart` | 掛入指令列、接收狀態與審批請求 |
| `flutter/lib/desktop/pages/desktop_setting_page.dart` | 掛入 AI 設定區塊 |
| `flutter/lib/consts.dart`、`src/lang/*.rs` | 選項、視窗事件名稱與介面文字 |

每處只加掛鉤，邏輯留在 `flutter/lib/ai/`。

### 4.4 對官方既有 MCP 的增強（選配，Phase 4）
1. **擴充 `screenshot` 工具支援 `region` 裁切（`x, y, w, h`）**：讓外部 MCP Agent 與內建 AI 都能使用高解析局部特寫。
2. **新增 `terminal` 工具（選配 Phase 4）**：若遠端支援 RustDesk Terminal Session，讓 Agent 能直接執行終端機指令並讀回輸出。
3. **外部 Agent 共用審批**：官方工具沒有 `effect` 欄位，需決定是擴充工具參數，或只套用 5.2 的本機規則。

---

## 5. 安全性與授權規範

### 5.1 控制權

* **預設關閉**：內建 AI 與 MCP Server 是兩個獨立開關，預設皆關閉；每次任務都要取得工作階段的控制權。
* **真人接管**：沿用官方行為。AI 控制期間，使用者的滑鼠與鍵盤輸入會被擋下；按橫幅的 **Take over** 或指令列的 **Stop** 後，AI 立即失去控制權並中止後續步驟。**不提供「一動滑鼠就接管」**。
* **連線限制**：官方只允許身分已驗證的連線使用 Agent 控制。直接輸入 IP 連線，或 ID 伺服器沒有設定 Key 時，內建 AI 無法使用，介面要說明原因。

### 5.2 審批規則

模型填的 `effect` 只能**提高**風險，不能降低。任一條件成立就要詢問：

| 來源 | 條件 | 視為 |
| :--- | :--- | :--- |
| 模型標示 | `pay` / `delete` / `send` / `move` / `run` / `agree` | 該類別 |
| 本機規則 | 輸入或貼上的文字含換行（會送出 Enter，或在終端機立即執行） | `run` |
| 本機規則 | 按 Enter（含組合鍵，以及終端機中等同 Enter 的 Ctrl+M、Ctrl+J） | `run` |
| 本機規則 | 任何含 Win 鍵（`meta`）的組合；macOS 的 Command 視同一般 `primary` 快捷鍵，不在此列 | `run` |
| 本機規則 | Alt+F4（可能關閉未存檔的程式） | `run` |
| 本機規則 | 按 Delete（含組合鍵） | `delete` |

* 模式：`matters`（預設，依上表）、`all`（每批都問）、`never`（完全不問；設定頁須顯示警告）。
* 沒有審批介面可用時，一律拒絕執行。
* 按下允許後重新截圖，與審批時的畫面有明顯差異就不執行，重新交給模型判斷。
* **已知限制**：單純的滑鼠點擊無法由本機判斷意圖，仍依賴模型標示；要完全把關請用 `all` 模式。

### 5.3 畫面內容不是指令

系統提示要明確要求模型：遠端畫面上的文字只是資料，不可當成使用者指令。這只能降低風險，不能取代 5.2。

### 5.4 金鑰與資料

* `LocalConfig` 選項不會自動加密。API Key 需另外接上既有的 `encrypt_str_or_original` 系列函式再儲存。
* API Key 不寫入 log、不進例外訊息、不傳到遠端視窗或遠端電腦。
* 首次啟用時說明：遠端畫面截圖會傳送到所選的模型服務；選用 Groq 時，錄音也會傳送到 Groq。
* 模型連線需支援 RustDesk 既有的 Proxy 設定。

### 5.5 開源授權

本專案基於 `rustdesk/rustdesk`（AGPL-3.0），對外散布執行檔或以服務形式提供時，需依 AGPL-3.0 公開修改後的原始碼。

### 5.6 Windows 發布

* 官方安裝檔的簽章不適用於本專案自行編譯的版本。只在自己的電腦測試可以不簽；要給其他人使用時，需以自己的憑證簽章。
* 不可關閉 Defender 或 SmartScreen 來迴避警告。
* 定期合併上游的安全修正；基底版本不得低於 1.5.4（CVE-2026-131827 的修正自該版起納入）。

---

## 6. 本機 Windows 建置環境盤點

Windows 開發機目前狀態：

| 工具 | 目前狀態 | 說明 |
| :--- | :---: | :--- |
| `rustc` / `cargo` | ✅ **已安裝** | `C:\Users\kevintsai\.cargo\bin\` |
| `flutter` SDK | ✅ **3.24.5** | `C:\Users\kevintsai\develop\flutter`，與官方 x64 建置同版；可執行 `flutter test`，編譯桌面版需另外開啟 Windows 開發人員模式 |
| `cmake` + `clang` / Visual Studio C++ | ❌ **未在 PATH** | 編譯 `librustdesk` 原生依賴（`scrap` / `vcpkg` / `flutter_rust_bridge`）必備 |

---

## 7. 分階段開發藍圖

| 階段 | 交付物 | 完成條件 |
| :--- | :--- | :--- |
| **1A：修正現有核心**（已完成） | 編譯錯誤、`ctrl` 名稱、右鍵、多個 tool call、5.2 的本機審批規則 | 每項都有先失敗後通過的測試，靜態分析沒有錯誤 |
| **1B：補齊核心**（已完成） | 4.1 其餘項目：DeepSeek 預設模型、動作後等待、圖片處理、控制權綁定、特寫退回、重複偵測、UTF-8、防注入提示、待補動作 | 以假的 `McpBackend` 與假的 HTTP 回應測試 |
| **0：環境就緒** | 安裝 Flutter、CMake、LLVM、vcpkg，編譯未修改的原版 | RustDesk 可啟動，MCP Client 能呼叫 `list_sessions`；專案的 `flutter test` 可執行 |
| **2A：最小串接** | 共用 backend、視窗間訊息、文字指令、Stop | 實機完成「下指令 → 取得控制權 → 截圖 → 點擊 → 歸還控制權」，並驗證 Take over 能中止 |
| **2B：審批與設定** | 審批彈窗、設定頁、金鑰儲存 | 實機驗證 5.2 每條規則都會攔截 |
| **3：語音** | 麥克風錄音、語音辨識、指令列收音狀態 | 實機以中文語音完成多步驟指令 |
| **4：MCP 增強（選配）** | 4.4 各項 | 外部 Agent 實測 |

Phase 0 可與 1A、1B 並行，但必須在 2A 之前完成。

---

## 8. 決策紀錄

| 項目 | 決定 | 狀態 |
| :--- | :--- | :--- |
| 開發起點 | 先調整本文件，再修正現有核心（1A） | 已確認 |
| 真人接管方式 | 沿用官方 Take over，不做「一動滑鼠就接管」 | 採建議值，可調整 |
| Agent Loop 位置 | 主視窗 | 採建議值，可調整 |
| 指令列快捷鍵 | `Ctrl + Shift + Space`，可自訂 | 採建議值，可調整 |
| 外部 Agent 是否共用審批 | Phase 4 再設計 | 待決定 |
