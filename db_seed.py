"""Load the optional development fixtures in dependency order."""
import asyncio
from pathlib import Path

import asyncpg

from config import settings

SEED_DIR = Path(__file__).resolve().parent / "db" / "seed"
SEED_FILES = ("01_iam.sql", "02_catalog.sql")


async def main() -> None:
    if settings.APP_ENV != "development":
        raise SystemExit("db-seed requires APP_ENV=development.")

    conn = await asyncpg.connect(settings.DATABASE_URL.get_secret_value())
    try:
        async with conn.transaction():
            await conn.execute("SELECT pg_advisory_xact_lock(hashtext('zolverz-api-schema-init'))")
            for filename in SEED_FILES:
                print(f"Loading {filename}...")
                await conn.execute((SEED_DIR / filename).read_text(encoding="utf-8"))
        print(f"Development fixtures ready in {await conn.fetchval('SELECT current_database()')}.")
    finally:
        await conn.close()


if __name__ == "__main__":
    asyncio.run(main())
