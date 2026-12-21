import psycopg2,json,urllib.request
from playwright.sync_api import sync_playwright
B="http://localhost:8765/index.html";res=[]
def ok(n,c,d=''):res.append(('PASS' if c else 'FAIL',n,str(d)[:120]))
db=psycopg2.connect(host="localhost",dbname="bibs",user="postgres",password="pw");db.autocommit=True;cur=db.cursor()
def call(fn,a,uid=None):
    rq=urllib.request.Request("http://localhost:8765/rest/v1/rpc/"+fn,data=json.dumps(a).encode(),headers={"Content-Type":"application/json",**({"Authorization":"Bearer "+uid} if uid else {})})
    return json.loads(urllib.request.urlopen(rq).read() or 'null')
cur.execute("insert into auth.users(email) values('o@x') returning id");uid=str(cur.fetchone()[0])
cur.execute("select v from bibs_private.config");call("owner_claim",{"p_code":cur.fetchone()[0]},uid)
slug=call("owner_create_group",{"p_name":"Fri"},uid)["slug"];cur.execute("select invite_code from groups");call("org_redeem",{"p_code":cur.fetchone()[0]},uid)
d="%064x"%7;call("claim_name",{"p_slug":slug,"p_device":d,"p_name":"Kieran","p_existing":False})
for w in range(2):call("join_game",{"p_slug":slug,"p_device":d});call("org_new_week",{"p_slug":slug},uid)
with sync_playwright() as p:
    br=p.chromium.launch(executable_path="/usr/bin/google-chrome",args=['--no-proxy-server']);pg=br.new_page(viewport={"width":390,"height":844},device_scale_factor=2);pg.route("**/fonts.*/**",lambda r:r.abort())
    errs=[];pg.on("pageerror",lambda e:errs.append(str(e)))
    pg.goto(B+"?owner");pg.evaluate(f"localStorage.setItem('bibs.session',JSON.stringify({{access_token:'{uid}',refresh_token:'{uid}',expires_at:9999999999,email:'o@x'}}))")
    pg.goto(B+"?g="+slug);pg.wait_for_selector("#t-org");pg.click("#t-org");pg.click("[data-o=money]");pg.wait_for_selector("[data-settling]")
    pg.click("[data-settling='Kieran']");pg.wait_for_selector("[data-amt]");pg.screenshot(path="shots/money_open.png")
    pg.click("[data-amt='9']");pg.wait_for_timeout(700);ok("One sub: toast says £9 still owed","still owes £9" in pg.inner_text("#toast"),pg.inner_text("#toast"))
    ok("Row now shows £9",'£9' in pg.inner_text(".lst"))
    pg.click("[data-settling='Kieran']");pg.wait_for_selector("#amt");pg.fill("#amt","20");pg.click("#saveamt");pg.wait_for_timeout(700);ok("Over-paying refused with message","only owes" in pg.inner_text("#toast"),pg.inner_text("#toast"))
    pg.click("[data-settling='Kieran']") if not pg.is_visible("#amt") else None
    pg.fill("#amt","4.50");pg.press("#amt","Enter");pg.wait_for_timeout(700);ok("Other amount via Enter",'still owes £4.50' in pg.inner_text("#toast"),pg.inner_text("#toast"))
    pg.click("[data-settling='Kieran']");pg.wait_for_selector("[data-amt]");ok("One-sub option hidden when less than a sub owed",pg.query_selector("[data-amt='9']") is None)
    pg.click("[data-amt]");pg.wait_for_timeout(700);ok("All of it: square","square" in pg.inner_text("#toast"))
    pg.goto(B+"?g="+slug);pg.evaluate("localStorage.setItem('bibs.dev','x')")
    print("page errors:",errs);br.close()
for r in res:print(*r)
print(sum(r[0]=='PASS' for r in res),'/',len(res))
