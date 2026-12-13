"""班次调整、订单查询、基础资料与系统管理页面。"""
import json
from datetime import date, datetime, time
from flask import abort, flash, redirect, render_template, request, session, url_for
import db


# 允许维护的字段与各页面的固定接口。
CATALOG = {
    "station": ("车站", "Station", ["站名", "城市", "站级"], ["station_name", "city", "station_grade"]),
    "line": ("线路", "Line", ["线路名称", "基准费率"], ["line_name", "base_rate"]),
    "stop": ("线路站点", "LineStop", ["到站偏移（分钟）", "累计里程"], ["arrive_offset_min", "distance_from_start"]),
    "vehicle": ("车辆", "Vehicle", ["车辆编号", "车型"], ["vehicle_no", "vehicle_type"]),
    "seat": ("座位类型", "SeatType", ["类型", "价格系数"], ["type_name", "price_factor"]),
    "user": (
        "用户与角色", "Staff",
        ["姓名", "角色编号", "窗口或闸口", "启用（1/0）"],
        ["user_name", "role_id", "window_no", "is_active"],
    ),
}


def departure(trip):
    return datetime.combine(trip["depart_date"], trip["depart_time"])


def upcoming(trips):
    now = datetime.now()
    return [trip for trip in trips if departure(trip) > now]


def register(app, access):
    @app.get("/orders")
    @access("CLERK", "PASSENGER")
    def history():
        rows = db.rows("EXEC dbo.sp_OrderHistory")
        return render_template("history.html", tickets=rows)

    @app.post("/group")
    @access("CLERK")
    def group():
        cards = request.form["cards"].split()
        result = db.rows("EXEC dbo.sp_GroupBooking ?,?,?,?,?,?,?,?", request.form["service"],
                         request.form["origin"], request.form["dest"], json.dumps(cards),
                         request.form["kind"], session["uid"], request.form["prefer"],
                         request.form["seat_type"])[0]
        return redirect(url_for("order", ticket=result["ticket_no"]))

    @app.get("/boarding")
    @access("GATE", "CLERK")
    def boarding():
        return render_template("boarding.html", rows=db.rows(
            "SELECT * FROM dbo.vw_ActualBoarding ORDER BY depart_date,service_code"))

    @app.route("/schedule", methods=["GET", "POST"])
    @access("DISPATCHER")
    def schedule():
        if request.method == "POST":
            try:
                day = date.fromisoformat(request.form["day"])
                clock = time.fromisoformat(request.form["clock"])
            except ValueError:
                abort(400, "发车日期或时间无效。")
            if datetime.combine(day, clock) <= datetime.now():
                abort(400, "请选择未来的发车时间。")
            clock = clock.strftime("%H:%M")
            if request.form["action"] == "create":
                db.rows("EXEC dbo.sp_PlanService ?,?,?,?,?", request.form["line"],
                        request.form["vehicle"], day, clock, request.form["seat"])
            else:
                db.rows("EXEC dbo.sp_Reschedule ?,?,?,?,?", request.form["service"],
                        day, clock, request.form["vehicle"], session["uid"])
            flash("班次已更新。")
            return redirect(url_for("schedule"))
        trips = db.rows(
            "SELECT * FROM dbo.vw_ServiceTimetable "
            "WHERE status=N'待发车' ORDER BY depart_date, depart_time"
        )
        return render_template(
            "schedule.html",
            options=db.rows("SELECT * FROM dbo.vw_ScheduleOptions ORDER BY kind,id"),
            trips=upcoming(trips),
            today=date.today(),
        )

    @app.route("/admin/<name>", methods=["GET", "POST"])
    @access("ADMIN")
    def catalog(name):
        if name not in CATALOG:
            abort(404)
        title, interface, labels, fields = CATALOG[name]
        if request.method == "POST":
            values = [request.form[key] or None for key in fields]
            # SQL 对象和参数个数仅由上述固定映射决定。
            placeholders = ",".join(["?"] * (len(values) + 2))
            db.rows(f"EXEC dbo.sp_Edit{interface} {placeholders}", request.form["id"], *values, session["uid"])
            flash("资料已保存。")
            return redirect(url_for("catalog", name=name))
        return render_template(
            "catalog.html", title=title, catalog=CATALOG, name=name, labels=labels,
            fields=fields, rows=db.rows(f"SELECT * FROM dbo.vw_Admin{interface} ORDER BY record_id"),
        )

    @app.get("/admin/log")
    @access("ADMIN")
    def logs():
        return render_template("logs.html", rows=db.rows(
            "SELECT TOP (300) * FROM dbo.vw_OperationLog ORDER BY log_id DESC"),
            roles=db.rows("SELECT * FROM dbo.vw_StationRoles ORDER BY role_id"))

