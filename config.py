from pathlib import Path
from typing import Literal
from urllib.parse import quote, urlsplit, urlunsplit
from pydantic import Field, SecretStr
from pydantic_settings import BaseSettings, SettingsConfigDict

# Folder that contains this config.py file
BASE_DIR = Path(__file__).resolve().parent


# The test database (APP_ENV test): PG_DATABASE + this, dbapp → dbappdev. Live: PG_DATABASE.
TEST_DATABASE_SUFFIX = "dev"


def with_database(server: str, name: str) -> str:
    """The server's URL + "/" + the database's name: postgresql://user:pass@postgres:5432 and dbapp give
    postgresql://user:pass@postgres:5432/dbapp. Its ?options stay at the end; a name it has is replaced."""
    return urlunsplit(urlsplit(server)._replace(path="/" + name))


def postgres_server_url(host: str, port: str, user: str, password: str) -> str:
    if not host or not port.isascii() or not port.isdecimal() or not 1 <= int(port) <= 65535:
        raise ValueError("Set PG_HOST and a PG_PORT between 1 and 65535.")
    if ":" in host and not host.startswith("["):
        host = f"[{host}]"
    return f"postgresql://{quote(user, safe='')}:{quote(password, safe='')}@{host}:{port}"


class Settings(BaseSettings):
    # Postgres & Server Settings
    APP_ENV: str = "test"  # "live": the live database; anything else: the test one (see DATABASE_URL)
    PG_HOST: str = "postgres-db"
    PG_PORT: str = "5432"
    PG_DATABASE: str = "appdb"  # the live database's name; the test one's: PG_DATABASE + "dev"
    PG_USER: str = ""
    PG_PASSWORD: SecretStr = SecretStr("")
    PG_ADMIN_USER: str = ""
    PG_ADMIN_PASSWORD: SecretStr = SecretStr("")
    HOST: str = "0.0.0.0"
    PORT: int = 3003
    # One database server for both: postgresql://user:pass@postgres:5432, without a database name.
    # config.py adds "/" + the database's name: APP_ENV live PG_DATABASE (dbapp), APP_ENV test
    # PG_DATABASE + "dev" (dbappdev). From then on DATABASE_URL is the whole URL the API uses.
    DATABASE_URL: SecretStr = SecretStr("")
    # db-init, db-copy and the optional ViteDash fixtures use the administrator login.
    DATABASE_ADMIN_URL: SecretStr = SecretStr("")

    def __init__(self, **kwargs):
        super().__init__(**kwargs)
        if not self.PG_DATABASE:
            raise ValueError("Set PG_DATABASE to the live database name.")
        database_url = self.DATABASE_URL.get_secret_value()
        if not database_url:
            password = self.PG_PASSWORD.get_secret_value()
            if not self.PG_USER or not password:
                raise ValueError("Set PG_USER and PG_PASSWORD, or provide DATABASE_URL.")
            database_url = postgres_server_url(self.PG_HOST, self.PG_PORT, self.PG_USER, password)
        if urlsplit(database_url).path.strip("/"):
            raise ValueError("DATABASE_URL is the database server only, without a database name "
                             "(postgresql://user:pass@postgres:5432): the name comes from PG_DATABASE, "
                             f"with APP_ENV test PG_DATABASE + '{TEST_DATABASE_SUFFIX}'")
        admin_url = self.DATABASE_ADMIN_URL.get_secret_value()
        if not admin_url:
            admin_password = self.PG_ADMIN_PASSWORD.get_secret_value()
            if self.PG_ADMIN_USER or admin_password:
                if not self.PG_ADMIN_USER or not admin_password:
                    raise ValueError("Set both PG_ADMIN_USER and PG_ADMIN_PASSWORD.")
                admin_url = postgres_server_url(
                    self.PG_HOST, self.PG_PORT, self.PG_ADMIN_USER, admin_password
                )
        name = self.PG_DATABASE if self.APP_ENV == "live" else self.PG_DATABASE + TEST_DATABASE_SUFFIX
        self.DATABASE_URL = SecretStr(with_database(database_url, name))
        if admin_url:
            self.DATABASE_ADMIN_URL = SecretStr(with_database(admin_url, name))

    # API keys live in the database only (iam.api_keys). The app's tables: every schema of the
    # database but the system ones and public (db.load_schema), so no list to keep here.

    # The system key (access.create_system_key): with this on, each start of the API makes a new one,
    # the Platform group's key with the team role and manage_members, valid for 24 hours, and shows it
    # once in the log; the one before stops working (several workers starting together make one). For
    # setting up or repairing: turn it off again once you have the key.
    CREATE_SYSTEM_KEY: bool = False

    # Opt in for one database only. Development and live share an env file.
    DEMO_DATABASE: str = ""

    @property
    def demo_enabled(self) -> bool:
        name = self.PG_DATABASE if self.APP_ENV == "live" else self.PG_DATABASE + TEST_DATABASE_SUFFIX
        return self.DEMO_DATABASE == name

    # Permissions (access.py): "enforce" refuses with 403; "report" only logs each refusal as a warning
    # and lets the call through, for switching them on while the frontend catches up
    ACCESS_MODE: Literal["enforce", "report"] = "enforce"

    # Privacy (records.py): a group statistic counting fewer units than this (members_counted: people,
    # or with aggregate_over 'direct' also the groups below) is withheld (value null, too_few true), and
    # so are the values of groups below whose statistics count fewer; one person's or two people's
    # values could otherwise be worked out from it. A statistic over two big subgroups counts 2 units:
    # it is withheld too (counting the people behind them would need the database to say so)
    MIN_GROUP_COUNT: int = Field(5, ge=1)

    # Join codes (redeem_group_code): tries per person that may fail within the window, then 429
    REDEEM_MAX_FAILURES: int = Field(10, ge=1)
    REDEEM_WINDOW_MINUTES: int = Field(15, ge=1)

    # Optional maintenance login and server-only delivery. No implicit retention.
    PRIVACY_DATABASE_URL: SecretStr = SecretStr("")
    AUDIT_RETENTION_DAYS: dict[str, int] = {}
    SMTP_HOST: str = ""
    SMTP_PORT: int = Field(587, ge=1, le=65535)
    SMTP_USER: str = ""
    SMTP_PASSWORD: SecretStr = SecretStr("")
    SMTP_FROM: str = ""
    SMTP_STARTTLS: bool = True

    # Database and Query Configurations
    MAX_ROWS: int = 200
    POOL_MIN: int = 1
    POOL_MAX: int = 10
    COMMAND_TIMEOUT: int = 30  # seconds

    # Auth0 settings, loaded from .env (required, must not be empty)
    AUTH_DOMAIN: str = "your-tenant.auth0.com"
    API_AUDIENCE: str = "your-api-audience"

    # Algorithm Auth0 uses to sign tokens
    ALGORITHMS: list[str] = ["RS256"]

    model_config = SettingsConfigDict(
        env_file=BASE_DIR / ".env",
        env_file_encoding="utf-8",
        hide_input_in_errors=True,
        extra="ignore",  # Ignores extra variables in .env instead of crashing
    )

settings = Settings()
