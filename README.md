# 📄 AI Research Paper Digest

An automated system that polls arXiv RSS feeds, downloads papers, extracts full text from PDFs, and generates structured AI analyses using Azure OpenAI (GPT-4o) — including summaries, key contributions, methodology breakdowns, and novelty scores (1–10) — so you can decide which papers are worth reading without scanning every abstract.

Includes a conversational AI chat agent for exploring your paper library through natural language.

---

## Features

- **Automated ingestion** — Polls arXiv RSS feeds every 6 hours, detects new papers by arXiv ID
- **Full-text analysis** — Downloads PDFs, extracts text via PyMuPDF, analyses the full paper (not just abstract)
- **Structured AI analysis** — Generates summary, key contributions, methodology, limitations, keywords, and novelty score (1–10) via Azure OpenAI GPT-4o
- **Daily digest** — Web dashboard showing the last 24 hours of papers, ranked by novelty score
- **Chat agent** — Conversational interface with tool-calling: search papers, compare methodologies, get personalized recommendations with dual scoring (novelty + relevance to your research interest)
- **MCP server** — Expose paper tools to AI assistants (Claude Desktop, etc.) via Model Context Protocol
- **Immediate processing** — When you add a category, papers are fetched and processed in the background immediately
- **Responsive UI** — Dark theme, works on desktop, tablet, and mobile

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
.venv\Scripts\activate  # Windows
# source .venv/bin/activate  # macOS/Linux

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

Run the server:

```bash
uvicorn app.main:app --host 0.0.0.0 --port 8000
```

Open `http://localhost:8000/ui`

### One-Click Azure Deployment

```powershell
.\deploy.ps1
```

This creates all Azure resources (Resource Group, PostgreSQL, Storage, Azure OpenAI with GPT-4o, Container Registry, App Service), builds the Docker image, deploys it, and opens the app in your browser.

**Parameters:**

```powershell
.\deploy.ps1 -Location westus3 -Prefix mydigest -OpenAIModel gpt-4o
```

**Tear down:**

```bash
az group delete --name rg-paper-digest --yes --no-wait
```

---

## Environment Variables

| Variable | Required | Default | Description |
|----------|----------|---------|-------------|
| `AZURE_OPENAI_ENDPOINT` | Yes | — | Azure OpenAI endpoint URL |
| `AZURE_OPENAI_API_KEY` | Yes | — | Azure OpenAI API key |
| `AZURE_OPENAI_DEPLOYMENT` | No | `gpt-4o` | Model deployment name |
| `DATABASE_URL` | Yes | `postgresql+asyncpg://localhost:5432/paper_digest` | PostgreSQL connection URL |
| `AZURE_BLOB_CONNECTION_STRING` | Yes | — | Azure Storage connection string |
| `AZURE_BLOB_CONTAINER_NAME` | No | `paper-pdfs` | Blob container name |
| `POLL_INTERVAL_HOURS` | No | `6` | Scheduler poll interval |
| `CATEGORIES_FILE` | No | `categories.yaml` | Seed categories file path |

---

## Adding Categories

Three ways:

1. **Web UI** — Navigate to `/ui/categories`, type a code like `cs.AI`, click Subscribe
2. **REST API** — `POST /categories` with `{"arxiv_code": "cs.AI"}`
3. **categories.yaml** — Edit the YAML file (synced on scheduler runs)

```yaml
categories:
  - name: "Artificial Intelligence"
    arxiv_code: "cs.AI"
  - name: "Machine Learning"
    arxiv_code: "cs.LG"
```

Browse all category codes: [arxiv.org/category_taxonomy](https://arxiv.org/category_taxonomy)

---

## Architecture

```
arXiv RSS Feeds ──▶ Poller ──▶ Dedup ──▶ Download PDF ──▶ Extract Text ──▶ Azure OpenAI ──▶ PostgreSQL
                                                                              (PyMuPDF)       (GPT-4o)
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
