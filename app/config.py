import os
import secrets

SECRET_KEY = os.environ.get("STATION_SECRET") or secrets.token_hex(32)
SERVER = os.environ.get("STATION_SERVER", r"localhost\SQLEXPRESS")
CONNECTION = (
    f"DRIVER={{ODBC Driver 18 for SQL Server}};SERVER={SERVER};"
    "DATABASE=StationTicketingDB;Trusted_Connection=yes;TrustServerCertificate=yes;"
)
