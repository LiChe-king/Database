import os
import re
import secrets
from functools import cache

SECRET_KEY = os.environ.get("STATION_SECRET") or secrets.token_hex(32)
DRIVER = "ODBC Driver 18 for SQL Server"


def installed_instances():
    import winreg

    path = r"SOFTWARE\Microsoft\Microsoft SQL Server\Instance Names\SQL"
    try:
        with winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE, path) as key:
            count = winreg.QueryInfoKey(key)[1]
            return [winreg.EnumValue(key, i)[0] for i in range(count)]
    except FileNotFoundError:
        return []


@cache
def local_server():
    server = os.environ.get("STATION_SERVER", "").strip()
    if not server:
        instances = installed_instances()
        if not instances:
            raise RuntimeError("未检测到本机 SQL Server 数据库引擎。请先安装 SQL Server 2025。")
        if len(instances) > 1:
            raise RuntimeError("检测到多个本机实例：" + "、".join(instances)
                               + r"。请设置 STATION_SERVER，例如 . 或 .\SQLEXPRESS。")
        server = "." if instances[0].upper() == "MSSQLSERVER" else ".\\" + instances[0]
    match = re.fullmatch(r"(?:\.|localhost|127\.0\.0\.1)(\\[\w$-]+)?", server, re.I)
    if not match:
        raise RuntimeError(r"只允许本机 SQL Server 实例，请将 STATION_SERVER 设置为 . 或 .\实例名。")
    return "." + (match[1] or "")


def connection_string(database):
    # 强制使用本机共享内存协议，不依赖 SQL Server 网络端口或 Browser 服务。
    return (
        f"DRIVER={{{DRIVER}}};SERVER=lpc:{local_server()};"
        f"DATABASE={database};Trusted_Connection=yes;TrustServerCertificate=yes;"
    )
