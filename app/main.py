import logging
from contextlib import asynccontextmanager

from fastapi import FastAPI
from fastapi.staticfiles import StaticFiles

from app.api.routes import router as api_router
from app.db.database import engine
from app.db.models import Base
from app.mcp.server import mcp
from app.scheduler.jobs import start_scheduler, stop_scheduler
from app.ui.views import ui_router

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")


@asynccontextmanager
async def lifespan(app: FastAPI):
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)
    start_scheduler()
    yield
    stop_scheduler()
    await engine.dispose()


app = FastAPI(title="AI Research Paper Digest", lifespan=lifespan)

app.include_router(api_router)
app.include_router(ui_router)
app.mount("/static", StaticFiles(directory="app/ui/static"), name="static")

# Mount MCP server
mcp_app = mcp.http_app(path="/mcp")
app.mount("/mcp", mcp_app)
