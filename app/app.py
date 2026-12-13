import hashlib
import io
import json
import re
from datetime import date, datetime, timedelta
from decimal import Decimal, InvalidOperation
from functools import wraps
from werkzeug.exceptions import HTTPException

import pyodbc
import qrcode
from flask import (Flask, abort, flash, g, redirect, render_template, request,
                   send_file, session, url_for)
from qrcode.image.svg import SvgPathImage

import operations
import config
import db

app = Flask(__name__)
app.secret_key = config.SECRET_KEY
app.config["SESSION_COOKIE_SAMESITE"] = "Lax"
HOME = {
    "PASSENGER": "booking",
    "CLERK": "booking",
    "GATE": "checkin",
    "DISPATCHER": "dispatch",
    "ADMIN": "reports",
}


def access(*roles):
    def decorate(view):
        @wraps(view)
        def wrapped(*args, **kwargs):
            if "role" not in session:
                return redirect(url_for("login"))
            if session["role"] not in roles:
                abort(403)
            if session["role"] != "PASSENGER":
                staff = db.rows("EXEC dbo.sp_CurrentStaff ?", session["uid"])
                if not staff or staff[0]["role_code"] != session["role"]:
                    session.clear()
                    flash("账号权限已更改，请重新登录。")
                    return redirect(url_for("login"))
                session.update(name=staff[0]["user_name"], window=staff[0]["window_no"])
            g.db_role = session["role"]
            return view(*args, **kwargs)
        return wrapped
    return decorate


def number(name):
    value = request.form.get(name, type=int)
    if value is None:
        abort(400, "请输入有效的数字。")
    return value


@app.errorhandler(pyodbc.Error)
def database_error(error):
    # THROW 的业务消息位于 ODBC 错误号前。仅展示业务消息。
    match = re.search(r"\[SQL Server\]([^\[]*?)\s*\(50\d{3}\)", str(error))
    if match:
        return render_template("error.html", message=match[1].strip()), 409
    if str(error.args[0]) in ("23000", "22001", "22003", "22018"):
        return render_template("error.html", message="资料与已有记录冲突，或字段超出允许范围。请核对输入。"), 400
    app.logger.exception("数据库操作失败")
    return render_template("error.html", message="数据库操作失败，请检查数据库连接及应用日志。"), 503


@app.errorhandler(HTTPException)
def http_error(error):
    default = {400: "请核对填写的信息。", 403: "当前账号无权访问该页面。", 404: "没有找到此页面或车票。"}
    message = error.description if not error.description.isascii() else default.get(error.code, "暂时无法完成操作，请重试。")
    return render_template("error.html", message=message), error.code


@app.context_processor
def navigation():
    role = session.get("role")
    return dict(today=date.today(), week="一二三四五六日", home_endpoint=HOME.get(role, "login"),
                search_endpoint="booking" if role in ("PASSENGER", "CLERK") else "search")


def travel_mode(default="铁路"):
    mode = request.args.get("mode", default)
    if mode not in ("公路", "铁路"):
        abort(400, "请选择公路或铁路。")
    return mode


def travel_day(default):
    try:
        day = date.fromisoformat(request.args["day"]) if request.args.get("day") else default
    except ValueError:
        abort(400, "乘车日期无效。")
    if day < date.today():
        abort(400, "请选择今天或以后的乘车日期。")
    return day


def login_target(role):
    # 限定站内目标，登录后保留查票条件，不接受任意跳转网址。
    if role == "PASSENGER":
        if request.args.get("next") == "history":
            return url_for("history", state=request.args.get("state"))
        if request.args.get("next") == "booking":
            return url_for("booking", mode=travel_mode(), day=request.args.get("day"),
                           origin=request.args.get("origin", type=int), dest=request.args.get("dest", type=int),
                           seat=request.args.get("seat", type=int), trip=request.args.get("trip", type=int))
    return url_for(HOME[role])


@app.route("/", methods=["GET", "POST"])
def login():
    if session.get("role") not in (None, "PASSENGER"):
        return redirect(url_for(HOME[session["role"]]))
    if request.method == "POST" and "role" not in session:
        if request.form.get("kind") == "passenger":
            people = db.rows("EXEC dbo.sp_IdentifyPassenger ?,?", request.form["card"],
                             request.form["phone"])
            if people:
                session.clear()
                session.update(role="PASSENGER", role_name="乘客", name=people[0]["passenger_name"],
                               passenger_id=people[0]["passenger_id"])
        else:
            digest = hashlib.md5(request.form["password"].encode()).hexdigest()
            staff = db.rows("EXEC dbo.sp_LoginStaff ?,?", request.form["login"], digest)
            if staff:
                user = staff[0]
                session.clear()
                session.update(
                    role=user["role_code"],
                    role_name=user["role_name"],
                    name=user["user_name"],
                    uid=user["user_id"],
                    window=user["window_no"],
                )
        if "role" not in session:
            flash("登录资料不匹配，请重新核对。")
        else:
            return redirect(login_target(session["role"]))
    g.db_role = "PASSENGER"
    mode = travel_mode()
    routes = {m: route_options(m) for m in ("铁路", "公路")}
    return render_template("login.html", routes=routes, mode=mode,
                           signin=request.form.get("kind") or request.args.get("signin"))


@app.post("/logout")
def logout():
    session.clear()
    return redirect(url_for("login"))


def booking_options(category):
    rows = db.rows("SELECT item_name FROM dbo.vw_BookingOptions WHERE category=? ORDER BY item_id",
                   category)
    return [row["item_name"] for row in rows]


def route_options(mode):
    # 用真实可售区间生成联动选项，改点、跨日和新增线路均无需写死站号。
    pairs = db.rows("""
        SELECT b.station_id AS origin, e.station_id AS dest,
               MIN(CONVERT(date,b.stop_at)) AS first_day
        FROM dbo.vw_ServiceStops b JOIN dbo.vw_ServiceStops e
          ON b.service_id=e.service_id AND b.seq_no<e.seq_no
        JOIN dbo.vw_ServiceTimetable s ON s.service_id=b.service_id
        WHERE s.transport_mode=? AND b.status IN (N'待发车',N'已发车')
          AND b.stop_at>SYSDATETIME()
        GROUP BY b.station_id,e.station_id
        ORDER BY MIN(s.line_code),MIN(b.seq_no),MIN(e.seq_no)
    """, mode)
    stations = db.rows("SELECT * FROM dbo.vw_BookingStations WHERE transport_mode=?", mode)
    names = {s["station_id"]: s["station_name"] for s in stations}
    destinations = {}
    first_days = {}
    for pair in pairs:
        start, end = pair["origin"], pair["dest"]
        if start in names and end in names:
            destinations.setdefault(start, []).append(end)
            first_days[start, end] = pair["first_day"]
    featured = []
    for start, ends in destinations.items():
        if len(ends) > 1:
            featured.append((start, ends[1]))
        if len(featured) == 3:
            break
    origin = next(iter(destinations), None)
    ends = destinations.get(origin, [])
    dest = ends[min(1, len(ends)-1)] if ends else None
    return dict(names=names, destinations=destinations, first_days=first_days, featured=featured,
                origin=origin, dest=dest, day=first_days.get((origin, dest), date.today()))


@app.get("/guide")
def guide():
    return render_template("guide.html")


@app.get("/timetable")
def timetable():
    mode = travel_mode()
    g.db_role = "PASSENGER"
    routes = route_options(mode)
    origin = request.args.get("origin", routes["origin"], type=int)
    if origin not in routes["destinations"]:
        origin = routes["origin"]
    day = travel_day(min((d for (a, _), d in routes["first_days"].items() if a == origin),
                         default=date.today()))
    rows = db.rows("""
        SELECT s.line_code,b.service_code,b.stop_at,e.stop_at AS arrive_at,e.station_id AS dest,
               s.end_station, s.start_station
        FROM dbo.vw_ServiceStops b JOIN dbo.vw_ServiceTimetable s ON s.service_id=b.service_id
        JOIN dbo.vw_BookingStations st ON st.station_name=s.end_station AND st.transport_mode=s.transport_mode
        JOIN dbo.vw_ServiceStops e ON e.service_id=b.service_id AND e.station_id=st.station_id
        WHERE b.seq_no<e.seq_no AND b.station_id=? AND s.transport_mode=? AND CONVERT(date,b.stop_at)=?
          AND b.status IN (N'待发车',N'已发车') AND b.stop_at>SYSDATETIME()
        ORDER BY b.stop_at,s.line_code
    """, origin, mode, day) if origin else []
    return render_template("timetable.html", routes=routes, origin=origin, mode=mode, day=day, rows=rows)


@app.get("/search")
def search():
    if session.get("role") in ("PASSENGER", "CLERK"):
        return redirect(url_for("booking", **{k: request.args[k] for k in ("origin","dest","day","mode") if k in request.args}))
    # 仅公开查票，使用既有查询视图与时刻表过程，不设置乘客身份。
    g.db_role = "PASSENGER"
    return show_trips(travel_mode())


@app.get("/booking")
@access("PASSENGER", "CLERK")
def booking():
    return show_trips(travel_mode("公路"))


def show_trips(mode):
    options = route_options(mode)
    destinations, first_days = options["destinations"], options["first_days"]
    origin = request.args.get("origin", options["origin"], type=int)
    ends = destinations.get(origin, [])
    dest = request.args.get("dest", ends[min(1, len(ends)-1)] if ends else None, type=int)
    if destinations and dest not in ends:
        flash("该区间暂无后续班次，请重新选择车站。")
        return redirect(url_for(request.endpoint, mode=mode))
    day = travel_day(first_days.get((origin, dest), date.today()))
    start = min(date.max - timedelta(days=6), max(date.today(), day - timedelta(days=3)))
    days = [start + timedelta(days=i) for i in range(7)]
    rows = db.rows("EXEC dbo.sp_QueryTimetable ?,?,?,?", origin, dest, day, mode) if ends else []
    trips = {}
    for row in rows:
        trips.setdefault(row["service_id"], []).append(row)
    seat_types = {r["seat_type_id"]: r["seat_type"] for r in rows}
    selected_trip = request.args.get("trip", type=int)
    selected_seat = request.args.get("seat", type=int)
    if selected_trip is not None and not any(
        r["seat_type_id"] == selected_seat and r["remaining"] > 0
        for r in trips.get(selected_trip, [])
    ):
        flash("所选班次或席别已不可预订，请重新选择。")
        selected_trip = selected_seat = None
    return render_template("booking.html", names=options["names"], destinations=destinations,
                           days=days, seat_types=seat_types, selected_trip=selected_trip,
                           selected_seat=selected_seat,
                           origin=origin, dest=dest, mode=mode, trips=trips.values(),
                           day=day, today=date.today(), first_day=first_days.get((origin, dest)),
                           preferences=booking_options("preference") if session.get("role") else [],
                           types=db.rows("SELECT * FROM dbo.vw_BookingTypes ORDER BY ticket_type_id"))


# 乘客自助、窗口售票：sp_SellTicket 在同一事务中先建单再加票。
@app.post("/book")
@access("PASSENGER", "CLERK")
def book():
    passenger = session.get("passenger_id")
    if session["role"] == "CLERK":
        found = db.rows("EXEC dbo.sp_FindPassenger ?", request.form["card"])
        if not found:
            abort(400, "未找到该证件对应的乘客。")
        passenger = found[0]["passenger_id"]
    result = db.rows(
        db.SELL, number("service"), number("origin"), number("dest"), passenger,
        number("kind"), request.form["prefer"], number("children"), number("seat_type"),
    )[0]
    return redirect(url_for("order", ticket=result["ticket_no"]))


def ticket_for_session(ticket):
    rows = db.rows("EXEC dbo.sp_OpenTicket ?", ticket)
    if not rows:
        abort(404, "未找到可查看的车票。")
    return rows[0]


# 乘客、窗口：订单确认与模拟支付
@app.get("/orders/<ticket>")
@access("PASSENGER", "CLERK")
def order(ticket):
    t = ticket_for_session(ticket)
    items = db.rows("SELECT ticket_no,passenger_name,seat_type,seat_no,fare FROM dbo.vw_MyTickets "
                    "WHERE order_no=? ORDER BY ticket_id", t["order_no"])
    return render_template("order.html", t=t, items=items)


@app.route("/orders/<ticket>/pay", methods=["GET", "POST"])
@access("PASSENGER", "CLERK")
def pay(ticket):
    t = ticket_for_session(ticket)
    methods = booking_options("payment_method") if session["role"] == "CLERK" else ["模拟支付"]
    if request.method == "POST" and t["pay_status"] == "待支付":
        method = request.form.get("method", "模拟支付")
        if method not in methods:
            abort(400)
        db.rows(db.PAY, t["order_id"], method)
        return redirect(url_for("eticket", ticket=ticket))
    return render_template("pay.html", t=t, methods=methods)


@app.get("/tickets/<ticket>")
@access("PASSENGER", "CLERK")
def eticket(ticket):
    return render_template("ticket.html", t=ticket_for_session(ticket))


@app.get("/tickets/<ticket>/qr")
@access("PASSENGER", "CLERK")
def qr(ticket):
    t = ticket_for_session(ticket)
    if t["status"] not in ("已售", "已检票"):
        abort(409)
    data = io.BytesIO()
    qrcode.make(ticket, image_factory=SvgPathImage).save(data)
    data.seek(0)
    return send_file(data, mimetype="image/svg+xml")


# 售票员：按票号、姓名或线路检索并办理退改签
@app.get("/service")
@access("CLERK")
def service():
    key = request.args.get("q", "").strip()
    pattern = "%" + key + "%"
    tickets = db.rows("""
        SELECT TOP (50) * FROM dbo.vw_AfterSales
        WHERE ticket_no LIKE ? OR passenger_name LIKE ?
          OR line_name LIKE ? OR order_no LIKE ? ORDER BY ticket_id DESC
    """, pattern, pattern, pattern, pattern)
    eligible = [t["ticket_id"] for t in tickets
                if t["status"] == "已售" and t["before_boarding"] and not t["original_no"]]
    trips = db.rows("EXEC dbo.sp_ChangeOptions ?", json.dumps(eligible)) if eligible else []
    by_line = {}
    for trip in trips:
        group = (trip["line_id"], trip["from_seq"], trip["to_seq"], trip["ticket_type_id"])
        by_line.setdefault(group, []).append(trip)
    return render_template("service.html", tickets=tickets, by_line=by_line, key=key)


@app.post("/service/<int:ticket>/refund")
@access("CLERK")
def refund(ticket):
    r = db.rows(db.REFUND, ticket, session["uid"], request.form.get("reason") or "旅客退票")[0]
    flash(f"退票成功。手续费 ¥{r['fee']}，实退 ¥{r['net']}。")
    return redirect(url_for("service", q=request.form.get("q", "")))


@app.post("/service/group/<int:order_id>/refund")
@access("CLERK")
def refund_group(order_id):
    result = db.rows("EXEC dbo.sp_RefundGroupOrder ?,?,?", order_id, session["uid"],
                     request.form.get("reason") or "团体整单退票")[0]
    flash(f"团体整单退票成功，共 {result['refunded']} 张，手续费 ¥{result['fee']}，实退 ¥{result['net']}。")
    return redirect(url_for("service", q=request.form.get("q", "")))


@app.post("/service/<int:ticket>/change")
@access("CLERK")
def change(ticket):
    choice = re.fullmatch(r"([0-9]{1,9})-([0-9]{1,9})", request.form.get("target", ""))
    if not choice:
        abort(400, "请选择目标班次和席别。")
    service_id, seat_type = map(int, choice.groups())
    r = db.rows(db.CHANGE, ticket, service_id, session["uid"], seat_type)[0]
    diff = r["difference"]
    price = f"已模拟补收 ¥{diff}" if diff > 0 else f"已模拟退回 ¥{-diff}" if diff < 0 else "无差额"
    flash(f"改签成功。新票 {r['number']}，座位 {r['seat']}，{price}。")
    return redirect(url_for("service", q=r["number"]))


# 检票员、售票员：按电子客票号核验
@app.route("/checkin", methods=["GET", "POST"])
@access("CLERK", "GATE")
def checkin():
    if request.method == "POST":
        gate = session["window"] if session["role"] == "GATE" else request.form["gate"]
        db.rows("EXEC dbo.sp_CheckIn ?,?,?", request.form["ticket"].strip(), gate, session["uid"])
        flash("检票成功。")
        return redirect(url_for("checkin"))
    return render_template("checkin.html")


# 调度员：班次、停班退款与区间票价
@app.get("/dispatch")
@access("DISPATCHER")
def dispatch():
    trips = db.rows("SELECT * FROM dbo.vw_ServiceTimetable ORDER BY depart_date,depart_time,service_code")
    now = datetime.now()
    for trip in trips:
        if trip["status"] == "待发车" and operations.departure(trip) <= now:
            trip["status"] = "已发车"
    rules = db.rows("SELECT * FROM dbo.vw_FareRules ORDER BY fare_rule_id")
    return render_template("dispatch.html", trips=trips, rules=rules)


@app.post("/dispatch/<int:service_id>/stop")
@access("DISPATCHER")
def stop(service_id):
    r = db.rows(db.STOP, service_id, request.form["reason"], session["uid"])[0]
    flash(f"班次已停开，已全额退票 {r['refunded']} 张。")
    return redirect(url_for("dispatch"))


@app.post("/fares/<int:rule>")
@access("DISPATCHER")
def fare(rule):
    try:
        amount = Decimal(request.form["fare"])
        if (
            not amount.is_finite()
            or not 0 <= amount <= Decimal("999999.99")
            or amount != amount.quantize(Decimal(".01"))
        ):
            raise ValueError
    except (InvalidOperation, ValueError):
        abort(400, "请输入有效的两位小数票价。")
    db.rows("EXEC dbo.sp_AdjustFare ?,?", rule, amount)
    flash("票价已更新。")
    return redirect(url_for("dispatch", _anchor="fares"))


# 管理员：统计报表
@app.get("/reports")
@access("ADMIN")
def reports():
    queries = [
        (
            "日结净收款", "成功收款及改签差额减实退金额（元）",
            "SELECT sale_date AS label, SUM(total_amount) AS value "
            "FROM dbo.vw_ClerkDailySales GROUP BY sale_date ORDER BY sale_date",
        ),
        (
            "班次峰值上座率", "区段最多已售座位 / 定员（%）",
            "SELECT service_code AS label, load_rate AS value "
            "FROM dbo.vw_ServiceLoadFactor ORDER BY service_id",
        ),
        (
            "退票统计", "退票数（张）",
            "SELECT refund_date AS label, SUM(refund_count) AS value "
            "FROM dbo.vw_RefundSummary GROUP BY refund_date ORDER BY refund_date",
        ),
        (
            "线路净营收排行", "有效票款与退票手续费（元）",
            "SELECT line_name AS label, revenue AS value "
            "FROM dbo.vw_LineRevenue ORDER BY revenue DESC, line_name",
        ),
    ]
    charts = []
    for title, unit, query in queries:
        rows = db.rows(query)
        charts.append({
            "title": title,
            "unit": unit,
            "labels": [str(row["label"]) for row in rows],
            "values": [str(row["value"]) for row in rows],
        })
    cash = sum((Decimal(value) for value in charts[0]["values"]), Decimal("0.00"))
    return render_template("reports.html", charts=charts, cash=f"{cash:,.2f}")


operations.register(app, access)


if __name__ == "__main__":
    from startup import main
    main(app)

