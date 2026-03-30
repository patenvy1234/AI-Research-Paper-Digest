# AI Research Paper Digest

A full-stack AI-powered research paper assistant that automatically monitors arXiv, downloads PDFs, extracts text, generates structured analyses using GPT-4o, and provides an interactive chat interface with tool-calling for exploring papers — all deployed to Azure with Container Apps, PostgreSQL, Blob Storage, and managed identity.

**Live URL**: `https://paperdigest-app.jollyground-595e8ef4.eastus2.azurecontainerapps.io/ui`

---

## Table of Contents

1. [Architecture Overview](#architecture-overview)
2. [Tech Stack](#tech-stack)
3. [Data Flow & Pipeline](#data-flow--pipeline)
4. [Database Design](#database-design)
5. [API Design](#api-design)
6. [Chat System with Function Calling](#chat-system-with-function-calling)
7. [Server-Sent Events (SSE)](#server-sent-events-sse)
8. [MCP Server (Model Context Protocol)](#mcp-server-model-context-protocol)
9. [Background Scheduler](#background-scheduler)
10. [PDF Processing Pipeline](#pdf-processing-pipeline)
11. [Azure Deployment Architecture](#azure-deployment-architecture)
12. [Authentication & Security](#authentication--security)
13. [Frontend Architecture](#frontend-architecture)
14. [Error Handling & Resilience](#error-handling--resilience)
15. [Quick Start](#quick-start)
16. [Interview Q&A — Every Concept Explained](#interview-qa--every-concept-explained)

---

## Architecture Overview

```
┌─────────────────────────────────────────────────────────────────────────┐
│                          Azure Container App                           │
│  ┌─────────┐  ┌──────────┐  ┌───────────┐  ┌────────┐  ┌───────────┐ │
│  │ FastAPI  │  │ Jinja2   │  │ Scheduler │  │ Chat   │  │ MCP       │ │
│  │ REST API │  │ UI       │  │ (APSched) │  │ Engine │  │ Server    │ │
│  └────┬─────┘  └────┬─────┘  └─────┬─────┘  └───┬────┘  └─────┬─────┘ │
│       │              │              │            │              │       │
│       └──────────────┴──────┬───────┴────────────┴──────────────┘       │
│                             │                                          │
│                      ┌──────┴──────┐                                   │
│                      │  SQLAlchemy │                                   │
│                      │  Async ORM  │                                   │
│                      └──────┬──────┘                                   │
└─────────────────────────────┼──────────────────────────────────────────┘
                              │
         ┌────────────────────┼────────────────────┐
         │                    │                    │
    ┌────┴─────┐     ┌───────┴──────┐     ┌───────┴──────┐
    │PostgreSQL│     │ Azure Blob   │     │ Azure OpenAI │
    │ (North   │     │ Storage      │     │ (GPT-4o)     │
    │  Europe) │     │ (eastus2)    │     │ (eastus2)    │
    └──────────┘     └──────────────┘     └──────────────┘
         │
    ┌────┴─────┐
    │  arXiv   │
    │ RSS + API│
    └──────────┘
```

### Key Design Decisions

| Decision | Why |
|---|---|
| **FastAPI** over Flask/Django | Native async support, automatic OpenAPI docs, Pydantic validation, built-in SSE via `StreamingResponse` |
| **SQLAlchemy 2.0 Async** over sync | Non-blocking DB queries, critical for SSE streaming and concurrent requests |
| **Container Apps** over App Service | Subscription had 0 VM quota for all App Service SKUs; Container Apps uses serverless workers |
| **Cross-region PostgreSQL** (northeurope) | PostgreSQL Flexible Server restricted in eastus2 and eastus for this subscription |
| **Managed Identity** for Blob Storage | Organization Azure Policy blocks shared key access; uses `DefaultAzureCredential` |
| **GPT-4o JSON mode** for analysis | `response_format={"type": "json_object"}` guarantees parseable structured output |
| **SSE over WebSockets** for chat | Simpler protocol, unidirectional server→client is sufficient, works through all proxies/CDNs |

---

## Tech Stack

| Layer | Technology | Purpose |
|---|---|---|
| **Runtime** | Python 3.11 | Async-native, type hints, pattern matching |
| **Web Framework** | FastAPI 0.115+ | REST API, SSE endpoints, auto-OpenAPI docs |
| **ASGI Server** | Uvicorn | Production ASGI server with HTTP/1.1 + H2 |
| **ORM** | SQLAlchemy 2.0 (async) | Declarative models, async sessions, relationship loading |
| **Database** | PostgreSQL 16 (Azure Flexible Server) | ACID transactions, JSON columns, full-text search |
| **Async DB Driver** | asyncpg | Fastest PostgreSQL driver for Python, C-extension based |
| **AI / LLM** | Azure OpenAI GPT-4o | Paper analysis (JSON mode), chat completions, function calling |
| **PDF Processing** | PyMuPDF (fitz) | Fast C-based PDF text extraction, handles scanned/embedded fonts |
| **Blob Storage** | Azure Blob Storage SDK (async) | Temporary PDF staging with managed identity auth |
| **RSS Parsing** | feedparser + arxiv library | arXiv RSS feed parsing + metadata enrichment via API |
| **HTTP Client** | httpx (async) | PDF downloads with redirect following and 5-min timeout |
| **Scheduler** | APScheduler (AsyncIOScheduler) | In-process background job scheduling, interval triggers |
| **Templating** | Jinja2 | Server-side HTML rendering for UI pages |
| **Config** | pydantic-settings | Type-safe config from environment variables + .env files |
| **MCP** | FastMCP | Model Context Protocol server for external AI agents |
| **Container** | Docker (python:3.11-slim) | 12-factor containerized deployment |
| **Identity** | azure-identity (DefaultAzureCredential) | Managed identity for Blob Storage access |
| **TLS** | certifi + ssl | SSL context for Azure PostgreSQL connections |

---

## Data Flow & Pipeline

### Ingestion Pipeline (runs every 6 hours + on startup)

```
1. sync_categories_from_yaml()
   ├── Read categories.yaml
   └── Upsert categories to DB (skip duplicates by arxiv_code)

2. poll_all_categories()
   ├── For each category:
   │   ├── GET https://rss.arxiv.org/rss/{category_code}
   │   ├── Parse RSS entries → extract arXiv IDs from links
   │   ├── Filter: skip IDs already in DB (dedup via get_existing_arxiv_ids)
   │   ├── Fetch full metadata via arxiv Python library (batch, 100/page, 3s delay)
   │   └── Bulk insert new papers with status=pending
   └── Return {category_name: new_paper_count}

3. process_pending_papers()
   ├── SELECT papers WHERE status = 'pending'
   └── For each paper:
       ├── Update status → 'processing'
       ├── download_pdf() → httpx GET to arXiv PDF, save to /data/
       ├── upload_to_blob() → Azure Blob, managed identity auth
       ├── extract_text() → PyMuPDF → full text string
       ├── analyze_paper() → GPT-4o with JSON mode
       │   ├── Input: title + abstract + full_text (truncated to 120K chars)
       │   ├── System prompt with scoring rubric (1-10 scale)
       │   └── Output: {summary, key_contributions, methodology, limitations, keywords, novelty_score}
       ├── create_analysis() → Save analysis to DB
       ├── Update status → 'done'
       ├── cleanup_local_files() → Delete local PDF
       └── delete_blob() → Delete temporary blob
```

### Why this order matters
- **Download before analyze**: Full PDF text gives much richer analysis than abstract alone
- **Upload to blob, then delete**: If processing fails, the blob exists for retry (defense-in-depth)
- **status state machine** (`pending → processing → done/failed`): Prevents double-processing on concurrent runs
- **Cleanup in `finally`**: Local disk space is always reclaimed, even if analysis fails

---

## Database Design

### Entity-Relationship Diagram

```
categories ──1:N──→ papers ──1:1──→ analyses
                       │
conversations ──1:N──→ messages
```

### Tables

#### `categories`
| Column | Type | Constraint | Purpose |
|---|---|---|---|
| id | INTEGER | PK, AUTOINCREMENT | — |
| name | STRING | NOT NULL | Display name |
| arxiv_code | STRING | UNIQUE, NOT NULL | e.g., "cs.AI" |
| description | STRING | NULLABLE | Optional description |
| added_at | DATETIME(tz) | DEFAULT now() | When subscribed |

#### `papers`
| Column | Type | Constraint | Purpose |
|---|---|---|---|
| id | INTEGER | PK | — |
| category_id | INTEGER | FK → categories.id, CASCADE | Parent category |
| arxiv_id | STRING | UNIQUE | e.g., "2603.26611v1" |
| title | STRING | NOT NULL | Paper title |
| authors | JSON | NOT NULL | Array of author names |
| abstract | TEXT | NOT NULL | Full abstract |
| pdf_url | STRING | NOT NULL | arXiv PDF download URL |
| published_at | DATETIME(tz) | NOT NULL | Original publish date |
| categories | JSON | NOT NULL | All arXiv categories the paper belongs to |
| journal_ref | STRING | NULLABLE | Journal reference if published |
| doi | STRING | NULLABLE | DOI if available |
| status | ENUM(pending,processing,done,failed) | DEFAULT pending | Processing state |
| error_message | TEXT | NULLABLE | Error details for failed papers |
| created_at | DATETIME(tz) | DEFAULT now() | When ingested |

#### `analyses`
| Column | Type | Constraint | Purpose |
|---|---|---|---|
| id | INTEGER | PK | — |
| paper_id | INTEGER | FK → papers.id, UNIQUE, CASCADE | 1:1 with paper |
| full_text | TEXT | NOT NULL | Extracted PDF text |
| summary | TEXT | NOT NULL | AI-generated summary |
| key_contributions | JSON | NOT NULL | Array of contribution strings |
| methodology | TEXT | NOT NULL | Methodology description |
| limitations | TEXT | NULLABLE | Limitations section |
| keywords | JSON | NOT NULL | Array of keyword strings |
| novelty_score | INTEGER | NOT NULL | 1-10 score |
| created_at | DATETIME(tz) | DEFAULT now() | When analyzed |

#### `conversations`
| Column | Type | Purpose |
|---|---|---|
| id | INTEGER PK | — |
| title | STRING | Auto-set from first message (first 60 chars) |
| research_interest | TEXT | User's focus area, influences scoring |
| created_at | DATETIME(tz) | — |
| updated_at | DATETIME(tz) | Auto-updated via `onupdate` |

#### `messages`
| Column | Type | Purpose |
|---|---|---|
| id | INTEGER PK | — |
| conversation_id | FK → conversations.id, CASCADE | Parent conversation |
| role | ENUM(user,assistant,tool) | OpenAI message role |
| content | TEXT, NULLABLE | Message text (null for tool_calls messages) |
| tool_calls | JSON, NULLABLE | Serialized tool call array from assistant |
| tool_call_id | STRING, NULLABLE | For role=tool messages, links to specific tool_call |
| created_at | DATETIME(tz) | — |

### Design Choices
- **JSON columns** for `authors`, `categories`, `keywords`, `key_contributions`, `tool_calls`: PostgreSQL natively indexes JSON, avoids many-to-many join tables for simple arrays
- **CASCADE deletes**: Deleting a category removes all its papers and analyses; deleting a conversation removes all messages
- **`uselist=False`** on Paper→Analysis relationship: Enforces 1:1 at ORM level (backed by UNIQUE constraint)
- **Ordered messages**: `order_by="Message.created_at"` on Conversation.messages ensures chat history is always chronological
- **`expire_on_commit=False`**: Prevents lazy-loading issues after commit in async context

---

## API Design

### RESTful Endpoints

| Method | Path | Purpose | Response |
|---|---|---|---|
| GET | `/categories` | List subscribed categories | `CategoryResponse[]` |
| POST | `/categories` | Add category + trigger background poll | `CategoryResponse` (201) |
| DELETE | `/categories/{id}` | Remove category (cascades) | 204 No Content |
| GET | `/papers` | List papers (filter by category_id, status) | `PaperResponse[]` |
| GET | `/papers/{id}/analysis` | Get analysis for a paper | `AnalysisResponse` |
| GET | `/daily-digest` | Papers analyzed in last 24h, by score | `DigestItem[]` |
| POST | `/process` | Manual trigger: poll feeds + process papers | `{new_papers_found, papers_processed}` |
| GET | `/last-updated` | When was the last analysis run | `{last_updated}` |
| GET | `/conversations` | List all chat conversations | JSON array |
| POST | `/conversations` | Create new conversation | `{id, title, research_interest}` (201) |
| GET | `/conversations/{id}/messages` | Get all messages in conversation | JSON array |
| DELETE | `/conversations/{id}` | Delete conversation + all messages | 204 |
| PUT | `/conversations/{id}/research-interest` | Update research focus | `{ok: true}` |
| POST | `/chat` | Send message, get SSE stream response | `text/event-stream` |

### Swagger UI
Auto-generated at `/docs` via FastAPI's built-in OpenAPI integration. Every endpoint, schema, and parameter is documented automatically from Python type hints and Pydantic models.

---

## Chat System with Function Calling

### How OpenAI Function Calling Works

The chat assistant uses GPT-4o's **parallel function calling** feature. The model can decide to call tools to retrieve data before answering.

#### Tool Definitions (7 tools)

| Tool | Purpose | Parameters |
|---|---|---|
| `get_daily_digest` | Recent papers ranked by novelty | (none) |
| `search_papers` | Full-text search across all papers | `query: string` |
| `get_paper_detail` | Full analysis for one paper | `paper_id: int` |
| `compare_papers` | Side-by-side comparison | `paper_ids: int[]` |
| `list_categories` | Show subscribed categories | (none) |
| `add_category` | Subscribe to new arXiv category | `arxiv_code: string` |
| `remove_category` | Unsubscribe from category | `category_id: int` |

#### Tool-Calling Loop (multi-round)

```python
for round_num in range(MAX_TOOL_ROUNDS):  # MAX = 5
    resp = await client.chat.completions.create(
        model=model, messages=history, tools=TOOLS, temperature=0.4
    )

    if choice.finish_reason == "tool_calls" or choice.message.tool_calls:
        # Model wants to call tools
        for tc in tc_list:
            result = await _exec_tool(tc.function.name, json.loads(tc.function.arguments))
            # Append tool result to conversation history
            history.append({"role": "tool", "content": result, "tool_call_id": tc.id})
    else:
        break  # Model is ready to respond

# Final streaming response with tool_choice="none" (no more tool calls)
stream = await client.chat.completions.create(
    model=model, messages=history, stream=True, tools=TOOLS, tool_choice="none"
)
```

#### Why `MAX_TOOL_ROUNDS = 5`?
Prevents infinite loops if the model keeps requesting tools. In practice, 1-2 rounds are typical (search → get_detail → respond).

#### Why `tool_choice="none"` in the final stream?
After all tool calls are resolved, we force the model to generate a text response. Without this, it might try to call more tools during streaming, which complicates the SSE flow.

#### Why `temperature=0.4`?
Low enough for consistency in tool-calling decisions, high enough for natural language variety in responses. The analysis uses `temperature=0.3` for even more deterministic structured output.

#### Message History Persistence
Every message (user, assistant, tool, tool_calls) is saved to PostgreSQL. This means:
- Conversations persist across browser sessions
- The full tool-calling context is available if you reload the page
- Messages with `tool_calls` have `content=null` (only the tool call data)
- Messages with `role="tool"` have a `tool_call_id` that links back to the specific tool call

---

## Server-Sent Events (SSE)

### What is SSE?
Server-Sent Events is a W3C standard for **unidirectional server-to-client** streaming over HTTP. Unlike WebSockets (bidirectional), SSE uses a standard HTTP response with `Content-Type: text/event-stream`.

### Protocol Format
```
data: {"type": "meta", "conversation_id": 42}\n\n
data: {"type": "tool", "name": "search_papers"}\n\n
data: {"type": "text", "content": "Based on "}\n\n
data: {"type": "text", "content": "the search "}\n\n
data: {"type": "text", "content": "results..."}\n\n
data: [DONE]\n\n
```

Each message is prefixed with `data: ` and terminated by `\n\n` (double newline).

### Implementation

**Server side** (FastAPI):
```python
@router.post("/chat")
async def chat_endpoint(body: ChatRequest):
    async def event_stream():
        yield f"data: {json.dumps({'type': 'meta', 'conversation_id': conv_id})}\n\n"
        async for chunk in chat.chat_stream(conv_id, body.message):
            yield f"data: {chunk}\n\n"
        yield "data: [DONE]\n\n"

    return StreamingResponse(event_stream(), media_type="text/event-stream")
```

**Client side** (JavaScript):
```javascript
const res = await fetch('/chat', { method: 'POST', body: JSON.stringify(body) });
const reader = res.body.getReader();
const decoder = new TextDecoder();

while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    buffer += decoder.decode(value, { stream: true });
    // Parse SSE lines, handle data types (meta, tool, text)
}
```

### Why SSE instead of WebSockets?

| SSE | WebSockets |
|---|---|
| Unidirectional (server → client) | Bidirectional |
| Standard HTTP — works through all proxies, CDNs, load balancers | Requires protocol upgrade, some proxies drop the connection |
| Automatic reconnection built into `EventSource` API | Manual reconnection logic needed |
| Simpler server implementation (`StreamingResponse`) | Requires WebSocket handler, connection management |
| Sufficient for LLM streaming (tokens flow server → client) | Needed only if client pushes data in real-time too |

### Why not use the browser `EventSource` API?
We use `fetch()` + `ReadableStream` instead of `EventSource` because:
1. **`EventSource` only supports GET** — we need POST with a JSON body
2. We need to stream from a POST request (send user message in body)
3. `ReadableStream` gives more control over buffering and parsing

### SSE Event Types in This App

| Type | Payload | Purpose |
|---|---|---|
| `meta` | `{conversation_id}` | Sent first — tells client which conversation was created/used |
| `tool` | `{name}` | Signals a tool is being called (displayed as a pill badge) |
| `text` | `{content}` | Incremental text token from GPT-4o streaming |
| `error` | `{content}` | Error message if something fails |
| `[DONE]` | — | Stream termination signal |

---

## MCP Server (Model Context Protocol)

### What is MCP?
Model Context Protocol is a standard for exposing tools to external AI agents (like Claude, Copilot, or other LLM-based assistants). It lets any MCP-compatible agent discover and call your application's tools.

### Implementation
```python
from fastmcp import FastMCP

mcp = FastMCP("Paper Digest Assistant")

@mcp.tool()
async def search_papers(query: str) -> str:
    """Search papers by keyword across titles, abstracts, summaries, and keywords."""
    papers = await crud.search_papers(query)
    # Format and return results
```

### Exposed MCP Tools (5)
1. `get_daily_digest` — Latest papers ranked by novelty
2. `search_papers` — Keyword search across all papers
3. `get_paper_analysis` — Detailed analysis for a specific paper
4. `add_category` — Subscribe to arXiv category
5. `list_categories` — List subscriptions

### How it's mounted
```python
mcp_app = mcp.http_app(path="/mcp")
app.mount("/mcp", mcp_app)
```
The MCP endpoint is at `/mcp` and supports the MCP HTTP transport protocol.

### Why MCP?
- Lets you use this app's data from any MCP-compatible AI agent
- No separate server needed — it's mounted as a sub-application in FastAPI
- Same data layer (CRUD functions) shared between REST API, UI, chat tools, and MCP tools

---

## Background Scheduler

### APScheduler Configuration
```python
scheduler = AsyncIOScheduler()

scheduler.add_job(
    poll_and_process,
    trigger=IntervalTrigger(hours=settings.poll_interval_hours),  # 6h
    id="poll_and_process",
    replace_existing=True,
)
# Catch-up run on startup
scheduler.add_job(poll_and_process, id="startup_catchup", replace_existing=True)
```

### Why in-process vs. Celery/Redis?
- **Single container deployment**: No need for separate worker processes
- **Low frequency**: 4 runs/day doesn't justify Celery + Redis infrastructure
- **AsyncIOScheduler**: Integrates natively with FastAPI's event loop — no thread pool needed
- **`replace_existing=True`**: Prevents duplicate jobs if the scheduler restarts

### Job Flow
```
poll_and_process()
  ├── sync_categories_from_yaml()    # Ensure YAML categories exist in DB
  ├── poll_all_categories()          # Fetch RSS for each category
  └── process_pending_papers()       # Download + analyze each new paper
```

---

## PDF Processing Pipeline

### Download
```python
async with httpx.AsyncClient(follow_redirects=True, timeout=300) as client:
    resp = await client.get(pdf_url)
    resp.raise_for_status()
    local_path.write_bytes(resp.content)
```
- **follow_redirects=True**: arXiv PDF URLs redirect (e.g., abs/ → pdf/)
- **timeout=300**: 5-minute timeout for large PDFs
- **async**: Non-blocking, doesn't hold the event loop

### Text Extraction
```python
doc = pymupdf.open(str(pdf_path))
for page in doc:
    text = page.get_text()
```
- **PyMuPDF (fitz)**: Written in C, ~10x faster than PyPDF2
- **Handles**: Embedded fonts, multi-column layouts, Unicode
- **Limitation**: Cannot OCR scanned-only PDFs

### Blob Storage (temporary staging)
```python
def _blob_service() -> BlobServiceClient:
    if settings.azure_blob_connection_string:
        return BlobServiceClient.from_connection_string(...)
    # Managed identity fallback
    from azure.identity.aio import DefaultAzureCredential
    return BlobServiceClient(account_url, credential=DefaultAzureCredential())
```
- **Dual auth**: Connection string (local dev) or managed identity (production)
- **Lazy import**: `DefaultAzureCredential` imported only when needed (heavy module)
- **Temp storage**: PDF is uploaded, text extracted, then blob is deleted

### Analysis via GPT-4o
- **JSON mode**: `response_format={"type": "json_object"}` ensures valid JSON output
- **120K char limit**: Truncates very long papers to fit context window
- **Structured scoring rubric**: System prompt defines 1-10 novelty scale with clear criteria
- **3 retries**: Exponential backoff (2s, 4s, 8s) for transient API errors

---

## Azure Deployment Architecture

### Resources

| Resource | Type | Region | Purpose |
|---|---|---|---|
| `rg-paper-digest` | Resource Group | eastus2 | Container for all resources |
| `paperdigest-app` | Container App | eastus2 | Application runtime |
| `paperdigest-env` | Container Apps Environment | eastus2 | Hosting environment with Log Analytics |
| `paperdigestacr` | Container Registry | eastus2 | Docker image storage |
| `paperdigest-ai` | Cognitive Services (OpenAI) | eastus2 | GPT-4o model deployment |
| `paperdigest-db` | PostgreSQL Flexible Server | northeurope | Relational database |
| `paperdigeststor` | Storage Account | eastus2 | Blob storage for temp PDFs |

### Why Cross-Region?
Azure PostgreSQL Flexible Server was **restricted** in eastus2, eastus, and southcentralus for this subscription. northeurope was the closest available region. The added latency (~50ms) is acceptable since DB queries are infrequent compared to LLM calls (~2-5s).

### Container Apps vs. App Service
```
App Service: 0 VM quota for ALL SKUs (Free, Basic, Standard, Premium)
Container Apps: Works (serverless, no VM quota needed)
```
Container Apps uses Kubernetes under the hood but abstracts away all infrastructure. It autoscales from 0 and charges per-second.

### Managed Identity for Blob Storage
```
Organization Azure Policy → blocks shared key access on storage accounts
Solution: System-assigned managed identity on Container App
         + "Storage Blob Data Contributor" role assignment
         + DefaultAzureCredential in app code
```

### Docker Build & Deploy
```bash
# Build in ACR (cloud-side, no local Docker needed)
az acr build --registry paperdigestacr --image paper-digest:v4 --file Dockerfile .

# Update Container App with new image
az containerapp update --name paperdigest-app --image paperdigestacr.azurecr.io/paper-digest:v4
```

### deploy.ps1 — Single-Click Deployment
The deployment script is **idempotent** — it checks for existing resources before creating:
```powershell
$existingAI = az cognitiveservices account show ... 2>$null
if ($existingAI) {
    Write-Host "Azure OpenAI already exists, reusing..."
} else {
    az cognitiveservices account create ...
}
```

10-step process:
1. Resource Group
2. PostgreSQL (northeurope)
3. Storage Account (policy-compliant: no shared key, no public access)
4. Azure OpenAI (reuse if exists)
5. Container Registry (reuse if exists)
6. Docker build in ACR
7. Container Apps environment
8. Container App with env vars
9. Managed identity + role assignment
10. Restart to pick up identity

---

## Authentication & Security

| Concern | Approach |
|---|---|
| **API Key storage** | Environment variables in Container App, never in code |
| **DB password** | Generated at deploy time (24 random chars + complexity), passed via env var |
| **Blob auth** | Managed identity (DefaultAzureCredential), no keys |
| **PostgreSQL TLS** | SSL required (`?ssl=require` in connection string), certifi CA bundle |
| **CORS** | Not explicitly configured (single-origin, UI served from same domain) |
| **Input validation** | Pydantic schemas validate all API inputs |
| **SQL injection** | SQLAlchemy parameterized queries, never raw SQL |
| **XSS** | `escapeHtml()` in chat.js, Jinja2 auto-escaping enabled by default |
| **Firewall** | PostgreSQL firewall allows only Azure services (0.0.0.0) |

---

## Frontend Architecture

### Pages
| Page | Route | Key Feature |
|---|---|---|
| **Digest** | `/ui` | Daily papers grid, manual refresh |
| **Browse** | `/ui/papers` | Full archive with search, category/score filters, sort, pagination |
| **Categories** | `/ui/categories` | Add/remove arXiv subscriptions |
| **Paper Detail** | `/ui/paper/{id}` | Full analysis, abstract, metadata |
| **Chat** | `/ui/chat` | Conversational AI with sidebar, tool pills, streaming |

### Design System
- **Dark theme**: CSS custom properties (`--bg: #0f0f0f`, `--accent: #6c63ff`)
- **Responsive layout**: CSS Grid (`paper-grid`) with `auto-fill, minmax(320px, 1fr)`
- **Score badges**: Color-coded (green >= 7, yellow >= 4, red < 4)
- **Keyword pills**: Rounded tags with subtle borders
- **Auto-submit filters**: `onchange="this.form.submit()"` on dropdowns
- **Hamburger menu**: Mobile-responsive navbar

### Chat Frontend
- **Sidebar**: List of conversations with delete button
- **Streaming**: `fetch()` + `ReadableStream` parses SSE chunks
- **Tool pills**: Animated badges show which tools are being called
- **Auto-title**: First message becomes conversation title
- **Research interest**: Per-conversation focus area, influences recommendations
- **URL sync**: `window.history.replaceState()` updates URL without reload

---

## Error Handling & Resilience

| Scenario | Handling |
|---|---|
| **PDF download fails** | Paper status → `failed`, error_message stored, processing continues for other papers |
| **Text extraction fails** | Falls back to abstract-only analysis: `"[Text extraction failed]\n\n{abstract}"` |
| **GPT-4o rate limit (429)** | OpenAI SDK auto-retries with 60s backoff |
| **GPT-4o analysis fails** | 3 retries with exponential backoff (2s, 4s, 8s) |
| **Invalid JSON from GPT-4o** | Retry loop catches `json.JSONDecodeError`, retries |
| **Missing JSON keys** | Explicit key validation: `required.issubset(data.keys())` |
| **Blob delete fails** | Warning logged, continues (blob is temporary anyway) |
| **Chat tool execution fails** | Returns error string to model: `"Error executing {name} — tool failed."` |
| **SSE stream fails** | `{"type": "error", "content": "Streaming failed — please retry."}` |
| **Scheduler job fails** | Exception caught and logged, scheduler continues for next interval |
| **Duplicate papers** | `arxiv_id UNIQUE` constraint + `get_existing_arxiv_ids()` pre-check |
| **Daily digest empty** | Fallback: returns latest 20 papers instead of empty list |

---

## Quick Start

### Prerequisites

- Python 3.11+
- An Azure subscription (for OpenAI, PostgreSQL, Blob Storage) or local PostgreSQL
- Azure CLI (`az`) installed

### Local Setup

```bash
cd AI-Research-Paper-Digest
python -m venv .venv
.venv\Scripts\activate        # Windows
# source .venv/bin/activate   # macOS/Linux
pip install -r requirements.txt
```

Create a `.env` file:
```env
AZURE_OPENAI_ENDPOINT=https://your-resource.openai.azure.com/
AZURE_OPENAI_API_KEY=your-key
AZURE_OPENAI_DEPLOYMENT=gpt-4o
DATABASE_URL=postgresql+asyncpg://user:pass@localhost:5432/paper_digest
AZURE_BLOB_CONNECTION_STRING=your-connection-string
```

Run:
```bash
uvicorn app.main:app --host 0.0.0.0 --port 8000
```

### One-Click Azure Deployment

```powershell
.\deploy.ps1
# Or with custom params:
.\deploy.ps1 -Location westus3 -DbLocation canadacentral -Prefix mydigest
```

### Tear Down

```bash
az group delete --name rg-paper-digest --yes --no-wait
```

---

## Interview Q&A — Every Concept Explained

### General Architecture

**Q: Why did you choose FastAPI over Flask or Django?**
A: FastAPI provides native async support (critical for concurrent SSE streams and non-blocking DB queries), automatic OpenAPI documentation from type hints, Pydantic validation for request/response schemas, and built-in `StreamingResponse` for SSE. Django would add ORM/admin overhead we don't need; Flask lacks native async.

**Q: Why not use a microservices architecture?**
A: For this scale (5 categories, ~100 papers/day), a monolith is simpler to deploy, debug, and operate. The scheduler, API, UI, and chat engine share the same database connection pool and ORM models. Splitting into microservices would add network latency, distributed transaction complexity, and infrastructure cost with no benefit at this scale.

**Q: How would you scale this if you had 10,000 categories and millions of papers?**
A: (1) Move the scheduler to a separate worker process or Azure Functions for horizontal scaling. (2) Use Celery + Redis for distributed task queues. (3) Add full-text search with PostgreSQL `tsvector` or Elasticsearch. (4) Cache daily digest with Redis (TTL=1h). (5) Use connection pooling (PgBouncer). (6) Shard the papers table by category or date range. (7) Add a CDN for static assets.

---

### Database & ORM

**Q: Why SQLAlchemy 2.0 async instead of Django ORM or raw SQL?**
A: SQLAlchemy 2.0's async mode lets us use `await` on every DB call, preventing request blocking. Declarative models give type safety and IDE autocompletion. `selectinload()` solves N+1 query problems. Raw SQL would lose schema migrations, relationship management, and type safety.

**Q: Explain the N+1 query problem and how you solve it.**
A: Without eager loading, querying 20 papers and then accessing `paper.analysis` for each would generate 21 queries (1 for papers + 20 for analyses). We use `selectinload(Paper.analysis)` which generates exactly 2 queries: one for papers, one for all their analyses (using `WHERE paper_id IN (...)`).

**Q: Why `expire_on_commit=False` in the session maker?**
A: In async SQLAlchemy, after `commit()`, accessing attributes would trigger lazy loading — but lazy loading requires a synchronous session, which isn't available in async context. `expire_on_commit=False` keeps the objects' attributes in memory after commit.

**Q: Why JSON columns instead of normalized tables for `authors`, `keywords`?**
A: These are simple arrays that we never query by individual element. A normalized `authors` table with a join table would add complexity (extra migrations, join queries) for no search benefit. PostgreSQL's JSON support is fast enough for filtering. If we needed "find all papers by Author X", we'd normalize.

**Q: Explain CASCADE deletes and why you chose them.**
A: When a category is deleted, all its papers and their analyses should be cleaned up too — orphaned papers with no category are meaningless. `ondelete="CASCADE"` at the DB level ensures referential integrity even if the ORM is bypassed. Same for conversations→messages.

**Q: How do you handle database migrations?**
A: Currently using `Base.metadata.create_all()` at startup, which creates tables if they don't exist but doesn't alter existing ones. For production schema changes, Alembic (included in requirements) would generate and apply incremental migrations.

---

### AI / LLM Integration

**Q: How does OpenAI function calling work?**
A: We define tool schemas (JSON Schema for each function's parameters) and pass them with `tools=[...]` to the chat completion API. The model can respond with `finish_reason="tool_calls"` and a list of function calls with arguments. We execute those functions, append results as `role="tool"` messages, and call the API again. This loop repeats until the model responds with text.

**Q: Why limit tool-calling rounds to 5?**
A: Prevents infinite loops where the model keeps calling tools without answering. In practice, 1-2 rounds are typical (e.g., search → get details → respond). 5 is a safety net.

**Q: What is JSON mode and why use it for analysis?**
A: `response_format={"type": "json_object"}` forces GPT-4o to output valid JSON. Without it, the model might include markdown formatting, explanatory text, or malformed JSON. Since we `json.loads()` the output and expect specific keys, guaranteed JSON prevents parsing failures.

**Q: How do you handle GPT-4o hallucinations?**
A: The system prompt for chat says "ALWAYS call tools before answering. NEVER answer from general knowledge." This prevents the model from making up papers. The tool results contain only real data from the database. For analysis, the model summarizes the actual paper text — hallucination risk is lower when working from source material.

**Q: What's the novelty scoring rubric?**
A: 1-3 (incremental, minor extensions), 4-5 (solid engineering/evaluation), 6-7 (novel approach, strong results), 8-9 (potential paradigm shift), 10 (landmark, redefines the field). This rubric is in the system prompt so GPT-4o applies consistent scoring. We also clamp: `max(1, min(10, int(score)))`.

**Q: Why `temperature=0.3` for analysis but `0.4` for chat?**
A: Analysis needs deterministic, consistent structured output — lower temperature reduces randomness. Chat needs slightly more creativity for natural conversation, but still low enough to keep tool-calling decisions reliable.

---

### SSE & Real-Time Streaming

**Q: What is Server-Sent Events and how does it differ from WebSockets?**
A: SSE is a W3C standard for unidirectional server→client streaming over HTTP/1.1. The server sends events as `data: ...\n\n` lines on a long-lived HTTP response with `Content-Type: text/event-stream`. WebSockets are bidirectional (client↔server) using a separate protocol after an HTTP upgrade handshake. SSE is simpler, works through all proxies/CDNs, and auto-reconnects.

**Q: Why SSE over WebSockets for the chat?**
A: LLM streaming is unidirectional — tokens flow only from server to client. The client sends one POST request (user message), then receives a stream of tokens. WebSockets would add complexity (connection management, heartbeats, reconnection) with no benefit since we don't need client→server streaming during a response.

**Q: Why `fetch()` + `ReadableStream` instead of the `EventSource` API?**
A: `EventSource` only supports GET requests. Our chat endpoint is POST (we send the user's message in the request body). `fetch()` with a `ReadableStream` reader gives us full control over the request method, headers, and body while still parsing the SSE format manually.

**Q: How does the SSE buffering work on the client?**
A: We accumulate incoming bytes in a buffer string. We split by `\n` to find complete lines. The last element (potentially incomplete) stays in the buffer. Lines starting with `data: ` are parsed as JSON. This handles the case where a single `read()` call returns partial lines or multiple lines at once.

**Q: What happens if the SSE connection drops mid-stream?**
A: The `fetch()` promise resolves with `done: true`. The try/catch in the client shows an error message. The partial response that was already streamed is visible to the user. The conversation history in the DB may be incomplete — the user can retry.

---

### MCP (Model Context Protocol)

**Q: What is MCP and why did you include it?**
A: MCP is a standard protocol for exposing tools to external AI agents. By mounting a FastMCP server at `/mcp`, any MCP-compatible agent (like Claude Desktop, VS Code Copilot, or custom agents) can discover and call our tools — search papers, get analyses, manage categories — without writing custom integration code.

**Q: How does MCP differ from OpenAI function calling?**
A: OpenAI function calling is specific to OpenAI's API — tools are defined in the request and executed by your code. MCP is an open protocol — any agent can discover your tools via the MCP endpoint. Think of MCP as a universal tool interface, while function calling is vendor-specific.

---

### Background Scheduling

**Q: Why APScheduler instead of Celery?**
A: APScheduler runs in-process with the FastAPI event loop — no external dependencies (Redis, RabbitMQ). For 4 jobs/day, Celery's infrastructure overhead isn't justified. APScheduler's `AsyncIOScheduler` integrates natively with `asyncio`.

**Q: What happens if the scheduler job fails?**
A: The exception is caught and logged in `poll_and_process()`. The scheduler continues running — the next interval (6 hours later) will retry. Papers that failed mid-processing have `status=failed` and won't be double-processed.

**Q: What about job persistence? What if the container restarts?**
A: Jobs are not persisted — the scheduler is recreated on startup with the same configuration plus a startup catch-up job. Since the job is idempotent (skips existing papers by arxiv_id), restarting just re-runs the poll, which is harmless.

---

### PDF Processing

**Q: Why PyMuPDF over PyPDF2 or pdfminer?**
A: PyMuPDF is a C-extension wrapper around MuPDF — it's 5-10x faster than pure-Python alternatives. It handles embedded fonts, Unicode, and multi-column layouts better. PyPDF2 struggles with complex academic paper layouts.

**Q: Why download the entire PDF instead of using the abstract?**
A: The full text (methodology, experiments, results) provides much richer analysis. Abstract-only analysis misses implementation details, experimental setup, and limitations. However, we fall back to abstract if text extraction fails.

**Q: Why upload to Blob Storage and then immediately delete?**
A: The blob upload is a staging step — if the analysis fails, we could retry from the blob without re-downloading. In practice, since the download is fast and arXiv is reliable, we delete immediately. This also satisfies a defense-in-depth pattern.

**Q: How do you handle very large PDFs?**
A: Text is truncated to 120,000 characters before sending to GPT-4o. This fits within the model's 128K context window with room for the system prompt and response. The download uses a 5-minute timeout.

---

### Azure & Cloud Architecture

**Q: Why cross-region deployment?**
A: Azure Policy restrictions and quota limits forced it. PostgreSQL was restricted in eastus2, eastus, and southcentralus. VM quotas for App Service were 0 across all SKUs in eastus2. Solution: PostgreSQL in northeurope, compute in eastus2 (Container Apps, no VM quota needed).

**Q: What is Managed Identity and how does it work?**
A: A system-assigned managed identity is an Azure AD identity automatically created and managed by Azure for the Container App. It gets a service principal that can be granted RBAC roles (like "Storage Blob Data Contributor") without any credentials in code. `DefaultAzureCredential` in the SDK automatically detects and uses this identity.

**Q: What is `DefaultAzureCredential` and why use it?**
A: It's a credential chain from `azure-identity` that tries multiple authentication methods in order: environment variables → managed identity → Azure CLI → VS Code → interactive browser. In production, it picks up the managed identity. In local development, it uses your Azure CLI login. One line of code works everywhere.

**Q: How does the deployment script handle idempotency?**
A: Each resource creation checks if the resource already exists: `az cognitiveservices account show ... 2>$null`. If it exists, the script says "reusing" and skips creation. This means you can run `deploy.ps1` multiple times without errors or duplicate resources.

**Q: What Azure Policies blocked the deployment?**
A: (1) `allowSharedKeyAccess=false` — storage accounts can't use connection strings, must use Entra ID auth. (2) `allowBlobPublicAccess=false` — no anonymous blob access. (3) PostgreSQL region restrictions. (4) VM quota=0 for all App Service SKUs. These are management-group-level policies common in enterprise Azure subscriptions.

**Q: How does Container Apps differ from App Service?**
A: Container Apps runs on Kubernetes (abstracted). It scales to zero, bills per-second, supports multiple containers, and doesn't require VM quotas. App Service requires pre-allocated VM SKUs (B1, S1, P1v3) with per-region quotas. Container Apps is better for containerized workloads; App Service is better for simple web apps with no Docker.

---

### Configuration & Environment

**Q: How does Pydantic Settings work?**
A: `pydantic-settings` maps environment variables to Python class attributes with type validation. `DATABASE_URL` env var → `settings.database_url: str`. It supports `.env` files, default values, and `extra="ignore"` to skip unknown env vars without errors.

**Q: Why not use a .env file in production?**
A: Container Apps injects environment variables directly into the container runtime. `.env` files are for local development only. In production, secrets should never be on disk — they're passed via `az containerapp update --set-env-vars`.

---

### Frontend & UI

**Q: Why Jinja2 server-side rendering instead of React/Vue?**
A: For a content-heavy read-mostly app, server-side rendering is simpler and faster. No build step, no JavaScript bundle, instant first paint. The only client-side JS is `chat.js` for the streaming chat — everything else is plain HTML/CSS.

**Q: How does the browse page pagination work?**
A: Server-side pagination using SQL `OFFSET` and `LIMIT`. The query `page=3&per_page=20` translates to `OFFSET 40 LIMIT 20`. Total count is computed separately with `SELECT COUNT(*)`. The template generates page links with the same filter params preserved in the URL.

**Q: How do the auto-submit filter dropdowns work?**
A: `<select onchange="this.form.submit()">` — when the user selects a new option, the form submits immediately as a GET request. All filter values are in the URL query string, so the page is bookmark-able and shareable.

**Q: How does the chat sidebar maintain state?**
A: `currentConversationId` is a JavaScript global. `window.history.replaceState()` updates the URL without page reload. The sidebar reloads via `fetch('/conversations')` after every action. The server provides the initial conversation ID via the Jinja2 template variable `INITIAL_CONVERSATION_ID`.

---

### Security

**Q: How do you prevent SQL injection?**
A: SQLAlchemy uses parameterized queries exclusively. Every `.where()`, `.filter()`, and `.ilike()` passes values as parameters, never string concatenation. The full-text search uses `f"%{query}%"` which is passed as a parameter to `ilike()`.

**Q: How do you prevent XSS in the chat?**
A: The `escapeHtml()` function creates a text node and reads `innerHTML`, which escapes all HTML entities. Jinja2 auto-escapes all `{{ }}` expressions by default. User messages and assistant responses are inserted as text content, not raw HTML.

**Q: How are API keys protected?**
A: Keys are injected as environment variables at the Container App level. They never appear in source code, Docker images, or logs (the startup log masks the DB URL by showing only the host portion).

---

### Testing & Debugging

**Q: How would you test this application?**
A: (1) **Unit tests**: Mock the OpenAI client, test `_exec_tool()` functions, test CRUD operations with a test database. (2) **Integration tests**: Use `TestClient` from FastAPI with a real PostgreSQL (Docker). (3) **E2E tests**: Playwright against the deployed app. (4) **Load tests**: Locust to simulate concurrent chat sessions.

**Q: How do you debug issues in production?**
A: Structured logging across all layers (88 log lines added). `az containerapp logs show --type console` streams logs. Key debug points: OpenAI API calls log `finish_reason` and tool calls; CRUD logs every create/update/delete; the scheduler logs paper counts per cycle.

**Q: What metrics would you add for production monitoring?**
A: (1) Papers processed per cycle and failure rate. (2) GPT-4o latency and token usage per analysis. (3) Chat response time (first token). (4) SSE stream duration. (5) DB query latency. (6) Blob upload/download size. These would go to Azure Application Insights.

---

### Concurrency & Async

**Q: Why async throughout the stack?**
A: (1) SSE streaming holds connections open for seconds — synchronous would block a thread per stream. (2) PDF downloads take 1-30 seconds — async lets other requests proceed. (3) GPT-4o calls take 2-10 seconds — async prevents thread starvation. (4) Uvicorn's async event loop handles thousands of concurrent connections on a single process.

**Q: What happens if two scheduler runs overlap?**
A: Paper deduplication prevents double-insertion (`arxiv_id UNIQUE` + pre-check). Status transitions (`pending → processing`) prevent double-processing. APScheduler's `replace_existing=True` prevents duplicate job registrations. However, there's no distributed lock — in a multi-replica deployment, you'd need a leader election or lock mechanism.

**Q: What's the Global Interpreter Lock (GIL) and does it affect this app?**
A: The GIL prevents true parallel Python execution. However, async I/O (HTTP calls, DB queries, file I/O) releases the GIL while waiting. Since this app is I/O-bound (network calls dominate), the GIL has minimal impact. CPU-bound work (PDF text extraction) is brief and handled by PyMuPDF's C code, which also releases the GIL.

---

### Design Patterns

**Q: What design patterns does this project use?**
A: (1) **Repository pattern**: `crud.py` abstracts all database access behind clean functions. (2) **Pipeline pattern**: `process_paper()` chains download → upload → extract → analyze → save. (3) **Strategy pattern**: `_blob_service()` selects connection string vs. managed identity auth. (4) **Observer pattern**: SSE streaming — the server pushes events, the client reacts. (5) **State machine**: Paper status transitions (pending → processing → done/failed). (6) **Factory pattern**: `AsyncAzureOpenAI` client construction in `_get_client()`.

---

*5 commits, ~3,500 lines of code, deployed to Azure and processing 132+ papers across 5 arXiv categories.*
                                                                                                  │
                                                                              ┌───────┬───────┬───┘
                                                                              ▼       ▼       ▼
                                                                           REST    Chat    MCP
                                                                           API     Agent   Server
                                                                              └───────┴───────┘
                                                                                      ▼
                                                                              Web UI (Jinja2)
```

---

## API

Full OpenAPI docs available at `/docs` when running.

| Method | Endpoint | Purpose |
|--------|----------|---------|
| GET | `/categories` | List subscribed categories |
| POST | `/categories` | Subscribe to arXiv category |
| DELETE | `/categories/{id}` | Unsubscribe |
| GET | `/papers` | List papers (filter by category/status) |
| GET | `/papers/{id}/analysis` | Get paper analysis |
| GET | `/daily-digest` | Last 24h papers ranked by score |
| POST | `/process` | Manual poll + process trigger |
| POST | `/chat` | Chat (SSE streaming) |
| GET/POST/DELETE | `/conversations/*` | Conversation management |

---

## Tech Stack

| Component | Technology |
|-----------|-----------|
| Runtime | Python 3.11 |
| Framework | FastAPI (async) |
| AI | Azure OpenAI GPT-4o (AI Foundry) |
| PDF Extraction | PyMuPDF |
| Database | Azure PostgreSQL + asyncpg |
| Storage | Azure Blob Storage (temp PDF staging) |
| Scheduler | APScheduler |
| MCP | FastMCP |
| Frontend | Jinja2 + vanilla JS |
| Container | Docker → Azure Container Registry → App Service |
