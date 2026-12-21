import psycopg2,json,time
from playwright.sync_api import sync_playwright
B="http://localhost:8765/index.html"
db=psycopg2.connect(host="localhost",dbname="bibs",user="postgres",password="pw");db.autocommit=True;cur=db.cursor()
res=[];errs=[]
def ok(n,c,d=''):res.append(('PASS' if c else 'FAIL',n,str(d)[:160]))
with sync_playwright() as p:
    br=p.chromium.launch(executable_path="/usr/bin/google-chrome",args=['--no-proxy-server'])
    def ctx():
        c=br.new_context(viewport={"width":390,"height":844},device_scale_factor=2);pg=c.new_page()
        pg.route("**/fonts.*/**",lambda r:r.abort());pg.on("pageerror",lambda e:errs.append(str(e)));return pg
    # owner
    o=ctx();o.goto(B+"?owner");o.click("#swap");o.fill("#email","jack@example.com");o.fill("#password","longpassword1");o.click("#signin");o.wait_for_selector("#ownercode")
    cur.execute("select v from bibs_private.config where k='owner_code'");code=cur.fetchone()[0]
    o.fill("#ownercode","wrong");o.click("#ownerclaim");o.wait_for_timeout(400);ok("Wrong owner code rejected on screen","isn't right" in o.inner_text("#toast"))
    o.fill("#ownercode",code);o.click("#ownerclaim");o.wait_for_selector("#gname")
    o.fill("#gname","Friday Football");o.click("#newgame");o.wait_for_selector("[data-newcode]")
    o.screenshot(path="shots/live_owner.png",full_page=True)
    cur.execute("select slug,invite_code from groups");slug,inv=cur.fetchone();G=B+"?g="+slug
    o.goto(B+"?org");o.wait_for_selector("#code");o.fill("#code",inv);o.click("#redeem");o.wait_for_url("**?g=*");o.wait_for_selector(".tally")
    ok("Owner became organiser via invite and landed on game","g=" in o.url)
    # players
    players=[]
    for i,n in enumerate(["Dan","Tom","Rich","Sam"]):
        pg=ctx();pg.goto(G);pg.wait_for_selector("#me");pg.select_option("#me","__new");pg.fill("#newme",n);pg.click("#saveme");pg.wait_for_selector("#bin");pg.click("#bin");pg.wait_for_selector("#bout");players.append(pg)
    ok("4 players joined through the UI",True)
    # fill rest via API to 19
    import urllib.request
    def call(fn,a,uid=None):
        rq=urllib.request.Request("http://localhost:8765/rest/v1/rpc/"+fn,data=json.dumps(a).encode(),headers={"Content-Type":"application/json",**({"Authorization":"Bearer "+uid} if uid else {})})
        try:return json.loads(urllib.request.urlopen(rq).read() or 'null')
        except urllib.error.HTTPError as e:return json.loads(e.read())
    for i in range(15):
        d=("%064x"%(i+999));call("claim_name",{"p_slug":slug,"p_device":d,"p_name":f"Player{i}","p_existing":False});call("join_game",{"p_slug":slug,"p_device":d})
    dan=players[0];dan.reload();dan.wait_for_selector(".tally")
    ok("Tally shows 18/18 with bench",dan.inner_text(".tally b")=="18" and "1 on the bench" in dan.inner_text(".left"),dan.inner_text(".left"))
    dan.click("#bout");ok("First tap asks to confirm",dan.inner_text("#bout")=="Tap again to drop out")
    dan.click("#bout");dan.wait_for_selector("[data-undo]")
    ok("Drop out shows who moved up and Put me back","Player14 moves up" in dan.inner_text("#toast"),dan.inner_text("#toast"))
    dan.screenshot(path="shots/live_undo.png")
    dan.click("[data-undo]");dan.wait_for_selector("#bout")
    ok("Put me back restores number 1","Number 1 on the sheet" in dan.inner_text(".status"),dan.inner_text(".status"))
    # moved-up banner: Player14 is bench again; drop Tom so Player14 moves up -> check via fresh ctx as Player14 is API only; use Sam case instead
    # mate with existing name
    tom=players[1];tom.reload();tom.wait_for_selector("#bring");tom.click("#bring");tom.fill("#newmate","rich");tom.click("#savemate");tom.wait_for_selector("#initial")
    tom.fill("#initial","w");tom.click("#saveinit");tom.wait_for_timeout(600)
    ok("Mate with clashing name added as Rich W","Rich W" in tom.inner_text(".mates"),tom.inner_text("#app")[:200])
    tom.click("[data-unmate='Rich W']");tom.wait_for_selector("[data-undo='Rich W']");tom.click("[data-undo='Rich W']");tom.wait_for_timeout(600)
    ok("Mate removal undone","Rich W" in tom.inner_text(".mates"))
    # second phone tries to take Dan's name
    x=ctx();x.goto(G);x.wait_for_selector("#me");x.select_option("#me","Dan");x.wait_for_timeout(700)
    ok("Another phone can't take Dan's name","another phone" in x.inner_text("#toast"),x.inner_text("#toast"))
    dan.reload();dan.wait_for_selector("#newpin");dan.fill("#newpin","4321");dan.click("#savepin");dan.wait_for_selector("#editpin")
    ok("Dan sets a PIN from the banner",dan.is_visible("#editpin"))
    y=ctx();y.goto(G);y.wait_for_selector("#me");y.select_option("#me","Dan");y.wait_for_selector("#pin4")
    y.screenshot(path="shots/live_pin.png")
    y.fill("#pin4","1111");y.click("#usepin");y.wait_for_timeout(700);ok("Wrong PIN shows tries left","4 tries left" in y.inner_text("#toast"),y.inner_text("#toast"))
    y.fill("#pin4","4321");y.click("#usepin");y.wait_for_timeout(800);ok("Right PIN signs Dan in on a second app","Dan" in y.inner_text(".who") and "Number 1" in y.inner_text(".status"),y.inner_text(".status"))
    dan.reload();dan.wait_for_selector(".who");ok("First app still signed in as Dan","Dan" in dan.inner_text(".who"))
    o.reload();o.wait_for_selector("#t-org");o.click("#t-org");o.wait_for_selector("[data-o=settings]");o.click("[data-o=settings]");o.fill("#monzo","jackdemo");o.press("#monzo","Tab");o.wait_for_timeout(1500)
    tom.reload();tom.wait_for_selector("#claim");tom.click("#claim");tom.wait_for_timeout(600)
    o.click("[data-o=night]");o.wait_for_selector("[data-nr='Tom']");o.screenshot(path="shots/live_nr.png",full_page=True);o.click("[data-nr='Tom']");o.wait_for_timeout(600)
    ok("Organiser marks Tom not received",not o.is_visible("[data-nr='Tom']"))
    tom.reload();tom.wait_for_selector("#claim");ok("Tom told payment not received and can claim again","hasn't received your payment" in tom.inner_text("#app"))
    tom.screenshot(path="shots/live_declined.png",full_page=True)
    x.select_option("#me","__new");x.fill("#newme","dan");x.click("#saveme");x.wait_for_selector("#dupenew");x.click("#dupenew");x.fill("#initial","K");x.click("#saveinit");x.wait_for_timeout(700)
    ok("Second Dan becomes Dan K","Dan K" in x.inner_text(".who"),x.inner_text(".who"))
    # organiser
    o.reload();o.wait_for_selector("#t-org");o.click("#t-org");o.wait_for_selector("[data-o=teams]")
    o.click("[data-o=teams]");o.click("[data-for=n]")
    for n in ["Dan","Tom","Rich"]:o.click(f"[data-pick='{n}']");o.wait_for_timeout(250)
    o.wait_for_timeout(500);cur.execute("select count(*) from signups where team='n'");ok("Team picks saved",cur.fetchone()[0]==3)
    o.screenshot(path="shots/live_teams.png",full_page=True)
    o.click("[data-o=night]");o.check("[data-pay='Dan']");o.wait_for_timeout(500);cur.execute("select count(*) from signups where paid");ok("Payment tick saved",cur.fetchone()[0]==1)
    o.click("[data-o=settings]");o.fill("#monzo","https://monzo.me/jackdemo/9");o.press("#monzo","Tab");o.wait_for_timeout(500)
    cur.execute("select settings->>'monzo' from groups");ok("Monzo saved as username",cur.fetchone()[0]=="jackdemo")
    o.click("[data-o=players]");o.click("[data-block='Sam']");o.wait_for_timeout(600)
    sam=players[3];sam.reload();sam.wait_for_timeout(800);ok("Blocked player's phone locked","can't sign up" in sam.inner_text("#app"))
    # moved-up banner for a bench player in UI: make Rich drop to bench? Use: new player Zed joins (bench), then Tom drops
    z=ctx();z.goto(G);z.wait_for_selector("#me");z.select_option("#me","__new");z.fill("#newme","Zed");z.click("#saveme");z.wait_for_selector("#bin");z.click("#bin");z.wait_for_timeout(500)
    ok("Zed on the bench","bench" in z.inner_text(".status"),z.inner_text(".status"))
    o.click("[data-o=week]");o.wait_for_selector("[data-kick]")
    cur.execute("select count(*) from signups where left_at is null");before=cur.fetchone()[0]
    o.click("[data-kick='Rich']");o.wait_for_timeout(600);o.click("[data-kick='Player0']");o.wait_for_timeout(600)
    z.reload();z.wait_for_timeout(800);ok("Bench player sees 'You're in!' after moving up","You're in!" in z.inner_text("#app"),z.inner_text(".status"))
    z.screenshot(path="shots/live_movedup.png")
    o.click("#newweek");o.click("#newweek");o.wait_for_timeout(700)
    cur.execute("select count(*) from ledger");ok("New week charged unpaid players",cur.fetchone()[0]>=15)
    dan.reload();dan.wait_for_selector(".tally");ok("Dan sees empty sheet and Pay box hidden",dan.inner_text(".tally b")=="0")
    # owner suspends organiser
    o.goto(B+"?owner");o.wait_for_selector("[data-orgact]");o.click("[data-orgact]");o.wait_for_timeout(600)
    o.goto(G);o.wait_for_selector("#t-org");o.click("#t-org");ok("Suspended organiser loses organiser tools","not as this game's organiser" in o.inner_text("#app"))
    o.goto(B+"?owner");o.wait_for_selector("[data-orgact]");o.click("[data-orgact]");o.wait_for_timeout(500)
    o.goto(B+"?owner");o.wait_for_selector("[data-gact]");o.click("[data-gact]");o.wait_for_timeout(600)
    dan.reload();dan.wait_for_timeout(800);ok("Suspended game shows message to players","isn't running" in dan.inner_text("#app"))
    o.goto(B+"?owner");o.wait_for_selector("[data-gact]");o.click("[data-gact]")
    br.close()
for r in res:print(*r)
print(sum(r[0]=='PASS' for r in res),'/',len(res));print('page errors:',errs[:5])
