"""本机建库和局域网 Web 服务入口。"""
import argparse
import os
import re
import socket
from contextlib import closing
from ipaddress import IPv4Address, IPv4Network
from pathlib import Path

import pyodbc
from apscheduler.schedulers.background import BackgroundScheduler
from waitress import create_server

import config
import db

SQL_DIR = Path(__file__).resolve().parents[1] / "db"
LAN_NETWORKS = tuple(map(IPv4Network, ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")))


def script_batches(scripts):
    return [
        (s.name, re.split(r"(?im)^[ \t]*GO[ \t]*$", s.read_text(encoding="utf-8-sig")))
        for s in scripts
    ]


def initialize():
    scripts = sorted(SQL_DIR.glob("0[1-8]_*.sql"))
    if [s.name[:2] for s in scripts] != [f"{i:02}" for i in range(1, 9)]:
        raise RuntimeError("请检查 db 目录，必须完整包含 01 至 08 各一份 SQL 脚本。")
    batches = script_batches(scripts)
    with closing(db.connect("master")) as conn, closing(conn.cursor()) as cursor:
        # 先独占创建新库。即使两个初始化进程同时启动，也只有一个能执行 07。
        try:
            cursor.execute("CREATE DATABASE StationTicketingDB")
        except pyodbc.Error as exc:
            if "(1801)" in str(exc):
                raise RuntimeError("StationTicketingDB 已存在，未执行任何初始化脚本。请运行 start.cmd。") from exc
            raise

        apply_batches(cursor, batches)


def apply_batches(cursor, batches):
    for name, statements in batches:
        print(f"正在执行 {name} …", flush=True)
        for index, sql in enumerate(statements, 1):
            if not sql.strip():
                continue
            try:
                cursor.execute(sql)
                while cursor.nextset():
                    pass
            except pyodbc.Error as exc:
                raise RuntimeError(f"{name} 第 {index} 批执行失败。请勿重复加载种子数据。\n{exc}") from exc


def upgrade():
    """仅升级上一版售票库。禁止执行重建表或初始化演示数据的脚本。"""
    scripts = [SQL_DIR / name for name in (
        "04_functions_queries.sql", "05_transactions.sql", "06_permissions.sql", "08_application.sql"
    )]
    with closing(db.connect()) as conn, closing(conn.cursor()) as cursor:
        conn.autocommit = False
        try:
            apply_batches(cursor, script_batches(scripts))
            apply_batches(cursor, [("铁路演示线路与排班", [
                "EXEC dbo.sp_PrepareDemoRail", "EXEC dbo.sp_FillDemoServices"
            ])])
            conn.commit()
        except Exception:
            conn.rollback()
            raise


def check_database():
    with closing(db.connect()) as connection:
        result = db.query(connection, """
            SELECT OBJECT_ID('dbo.sp_LoginStaff','P') AS staff,
                   OBJECT_ID('dbo.sp_IdentifyPassenger','P') AS passenger,
                   OBJECT_ID('dbo.sp_ReleaseExpiredOrders','P') AS release_orders,
                   OBJECT_ID('dbo.sp_Reschedule','P') AS reschedule,
                   OBJECT_ID('dbo.sp_RefreshServices','P') AS refresh_services,
                   OBJECT_ID('dbo.sp_FillDemoServices','P') AS fill_services,
                   OBJECT_ID('dbo.sp_RefundGroupOrder','P') AS group_refund,
                   OBJECT_ID('dbo.vw_ServiceStops','V') AS stops,
                   OBJECT_ID('dbo.vw_MyTickets','V') AS my_tickets,
                   OBJECT_ID('dbo.sp_BookForSession','P') AS booking,
                   OBJECT_ID('dbo.fn_ClassAvailability','IF') AS classes,
                   OBJECT_ID('dbo.sp_ChangeOptions','P') AS change_options,
                   USER_ID('u_gate') AS gate_user,
                   USER_ID('u_jobs') AS job_user
        """)
    if not all(result[0].values()):
        raise RuntimeError("数据库缺少售票接口。上一版请运行 start.cmd --upgrade-db。勿对已有库重跑 07。")


def lan_addresses():
    try:
        addresses = socket.gethostbyname_ex(socket.gethostname())[2]
    except OSError:
        return []
    return sorted({ip for ip in addresses if any(IPv4Address(ip) in net for net in LAN_NETWORKS)})


def serve(app, local_only=False):
    port = os.environ.get("STATION_PORT", "5000")
    if not re.fullmatch(r"[0-9]{1,5}", port) or not 1 <= int(port) <= 65535:
        raise RuntimeError("STATION_PORT 必须是 1 至 65535 之间的整数。")
    db.rows("EXEC dbo.sp_RefreshServices")
    db.rows("EXEC dbo.sp_FillDemoServices")
    addresses = ["127.0.0.1"] if local_only else ["127.0.0.1", *lan_addresses()]
    listen = " ".join(f"{ip}:{port}" for ip in addresses)
    try:
        server = create_server(app, listen=listen)
    except OSError as exc:
        raise RuntimeError(f"无法监听 {listen}，请检查网卡地址或通过 STATION_PORT 更换端口。\n{exc}") from exc

    scheduler = BackgroundScheduler()
    scheduler.add_job(db.rows, "interval", seconds=30, args=["EXEC dbo.sp_RefreshServices"])
    scheduler.add_job(db.rows, "cron", hour=0, minute=0, args=["EXEC dbo.sp_FillDemoServices"],
                      misfire_grace_time=None)
    scheduler.start()
    try:
        for ip in addresses:
            label = "本机" if ip == "127.0.0.1" else "局域网"
            print(f"{label}访问  http://{ip}:{port}/")
        if not local_only and len(addresses) == 1:
            print("未检测到局域网私有 IPv4 地址。连接网络后请重新启动。")
        print("仅供可信局域网演示，按 Ctrl+C 停止服务。", flush=True)
        server.run()
    finally:
        scheduler.shutdown()


def main(app):
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--upgrade-db", action="store_true", help="保留已有数据，升级接口与角色权限")
    mode.add_argument("--init-db", action="store_true", help="只在本机创建新库并加载演示数据")
    mode.add_argument("--local-only", action="store_true", help="仅允许本机浏览器访问")
    args = parser.parse_args()
    try:
        if config.DRIVER not in pyodbc.drivers():
            raise RuntimeError(f"请在本机安装 {config.DRIVER}（64 位）。")
        print("本机 SQL Server 实例", config.local_server(), flush=True)
        if args.init_db:
            initialize()
        elif args.upgrade_db:
            upgrade()
        check_database()
        if args.upgrade_db:
            print("本机售票库升级完成。请重新运行 start.cmd。")
        elif args.init_db:
            print("本机售票库初始化完成。请运行 start.cmd 启动服务。")
        else:
            serve(app, local_only=args.local_only)
    except pyodbc.Error as exc:
        raise SystemExit("无法使用本机售票库，请检查 SQL Server 服务、共享内存协议和 Windows 账号权限。"
                         f"\n首次建库请运行 init-db.cmd。\n{exc}") from exc
    except (RuntimeError, OSError) as exc:
        raise SystemExit(str(exc)) from exc
