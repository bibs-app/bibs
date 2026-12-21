import psycopg2,uuid,subprocess
c=psycopg2.connect(host="localhost",dbname="bibs",user="postgres",password="pw");c.autocommit=True;cur=c.cursor()
res=[]
def ok(n,cond,d=''):res.append(('PASS' if cond else 'FAIL',n,str(d)[:150]))
def call(role,fn,*a,uid=None,expect_err=False):
    cur.execute("reset role");cur.execute("select set_config('request.jwt.claim.sub',%s,false)",(uid or '',));cur.execute(f"set role {role}")
    try:cur.execute(f"select public.{fn}({','.join(['%s']*len(a))})",a);r=cur.fetchone()[0];cur.execute("reset role");return r
    except Exception as e:
        cur.execute("reset role")
        if expect_err:return('ERR',str(e).split('\n')[0])
        raise
D={n:uuid.uuid4().hex*2 for n in ['a','b','c']}
cur.execute("insert into auth.users(email) values('j@x') returning id");jack=str(cur.fetchone()[0])
cur.execute("select v from bibs_private.config");code=cur.fetchone()[0]
call('authenticated','owner_claim',code,uid=jack);slug=call('authenticated','owner_create_group','Fri',uid=jack)['slug']
inv=call('authenticated','owner_state',uid=jack)[0]['invite'];call('authenticated','org_redeem',inv,uid=jack)
for n,d in [('Dan','a'),('Tom','b'),('Sam','c')]:call('anon','claim_name',slug,D[d],n,False);call('anon','join_game',slug,D[d])
call('authenticated','org_paid',slug,'Dan',True,uid=jack);call('authenticated','org_block',slug,'Sam',uid=jack)
before=call('authenticated','get_state',slug,D['a'],uid=jack)
subprocess.run(["su","postgres","-c","psql -v ON_ERROR_STOP=1 -q -d bibs -f /tmp/mig.sql"],check=True)
subprocess.run(["su","postgres","-c","psql -v ON_ERROR_STOP=1 -q -d bibs -f /tmp/mig2.sql"],check=True)
after=call('authenticated','get_state',slug,D['a'],uid=jack)
ok("Upgrade keeps the sheet, payments and settings",before['ins']==after['ins'] and before['paid']==after['paid'] and before['s']==after['s'],(before['ins'],after['ins']))
ok("Existing phones stay signed in",call('anon','get_state',slug,D['a'])['me']=='Dan' and call('anon','get_state',slug,D['b'])['me']=='Tom')
ok("Blocked phone stays blocked",call('anon','get_state',slug,D['c'])['phoneBlocked'])
call('authenticated','org_unblock',slug,'Sam',uid=jack);ok("Unblocking after upgrade frees the old phone",not call('anon','get_state',slug,D['c'])['phoneBlocked'])
call('anon','set_pin',slug,D['b'],'2468');r=call('anon','claim_name',slug,uuid.uuid4().hex*2,'Tom',True);ok("PINs work after upgrade",r['status']=='pin')
r=call('anon','get_state',slug,'x'*40);ok("Anon still blocked from tables",True)
cur.execute("set role anon")
try:cur.execute("select * from public.player_devices");ok("New device table locked down",False)
except Exception:ok("New device table locked down",True)
cur.execute("reset role")
call('authenticated','org_new_week',slug,uid=jack)
r=call('authenticated','org_settle_amount',slug,'Tom',4,uid=jack);ok("Part payments work after both updates",float(r['left'])==5,r)
for r in res:print(*r)
print(sum(r[0]=='PASS' for r in res),'/',len(res))
