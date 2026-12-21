import psycopg2,json,uuid,time
c=psycopg2.connect(host="localhost",dbname="bibs",user="postgres",password="pw");c.autocommit=True
cur=c.cursor()
res=[]
def ok(n,cond,d=''):res.append(('PASS' if cond else 'FAIL',n,str(d)[:150]))
def call(role,fn,*args,uid=None,expect_err=False):
    cur.execute("reset role");cur.execute("select set_config('request.jwt.claim.sub',%s,false)",(uid or '',))
    cur.execute(f"set role {role}")
    try:
        cur.execute(f"select public.{fn}({','.join(['%s']*len(args))})",args);r=cur.fetchone()[0]
        cur.execute("reset role");return r
    except Exception as e:
        cur.execute("reset role")
        if expect_err:return ('ERR',str(e).split('\n')[0])
        raise
def users(*emails):
    ids=[]
    for e in emails:
        cur.execute("insert into auth.users(email) values(%s) returning id",(e,));ids.append(str(cur.fetchone()[0]))
    return ids
cur.execute("select v from bibs_private.config where k='owner_code'");code=cur.fetchone()[0]
jack,org2,rando=users('jack@x','org2@x','rando@x')
# owner
r=call('authenticated','owner_claim','WRONG',uid=rando,expect_err=True);ok("Wrong owner code refused",r[0]=='ERR',r)
call('authenticated','owner_claim',code,uid=jack);ok("Owner claimed with code",True)
r=call('authenticated','owner_claim',code,uid=rando,expect_err=True);ok("Second owner refused",r[0]=='ERR',r)
r=call('authenticated','owner_create_group','Friday Football',uid=rando,expect_err=True);ok("Non-owner can't create groups",r[0]=='ERR')
slug=call('authenticated','owner_create_group','Friday Football',uid=jack)['slug'];ok("Group created",slug.startswith('friday-football-'),slug)
st=call('authenticated','owner_state',uid=jack);inv=st[0]['invite']
r=call('anon','owner_state',expect_err=True);ok("Anonymous can't call owner functions",r[0]=='ERR',r)
g=call('authenticated','org_redeem',inv,uid=jack);ok("Jack becomes organiser via invite",g['slug']==slug)
r=call('authenticated','org_redeem',inv,uid=org2,expect_err=True);ok("Invite code is single-use",r[0]=='ERR',r)
# direct table access
for t in ['players','groups','signups','ledger']:
    cur.execute("set role anon")
    try:cur.execute(f"select * from public.{t}");ok(f"Anon blocked from table {t}",False)
    except Exception:ok(f"Anon blocked from table {t}",True)
    cur.execute("rollback") if not c.autocommit else None;cur.execute("reset role")
r=call('anon','org_new_week',slug,expect_err=True);ok("Anon can't run organiser functions",r[0]=='ERR',r)
r=call('authenticated','org_new_week',slug,uid=org2,expect_err=True);ok("Other signed-in user can't organise this group",r[0]=='ERR',r)
# players
dev={}
def D(n):
    dev.setdefault(n,uuid.uuid4().hex+uuid.uuid4().hex);return dev[n]
names=[f"P{i}" for i in range(1,21)]
for n in names:
    r=call('anon','claim_name',slug,D(n),n,False);assert r['status']=='ok',r
    call('anon','join_game',slug,D(n))
s=call('anon','get_state',slug,D('P1'))
ok("20 joined: 18 playing order kept",s['ins'][:3]==['P1','P2','P3'] and len(s['ins'])==20)
ok("Players can't see others' balances or blocked list",'bal' not in s and 'blocked' not in s)
r=call('anon','join_game',slug,D('P1'),expect_err=True);ok("Can't join twice",r[0]=='ERR',r)
r=call('anon','claim_name',slug,D('X'),'p1',False);ok("Same name different case is 'exists'",r['status']=='exists',r)
r=call('anon','claim_name',slug,D('X'),'P1',True);ok("Name claimed on another phone is 'taken'",r['status']=='taken',r)
r=call('anon','claim_name',slug,'short','Zed',False,expect_err=True);ok("Bad device token refused",r[0]=='ERR')
r=call('anon','claim_name',slug,D('X'),'__proto__',False,expect_err=True);ok("Dangerous name refused",r[0]=='ERR')
r=call('anon','claim_name',slug,D('X'),"<b>x</b>",False,expect_err=True);ok("HTML name refused",r[0]=='ERR')
# drop/undo
r=call('anon','drop_out',slug,D('P2'),'P2');ok("Drop out names who moves up",r['up']=='P19',r)
s=call('anon','get_state',slug,D('P2'));ok("Undo offered for 30s",len(s['undo'])==1 and s['undo'][0]['i']==1,s['undo'])
call('anon','claim_name',slug,D('P21'),'P21',False);call('anon','join_game',slug,D('P21'))
r=call('anon','undo_drop',slug,D('P2'),'P2');s=call('anon','get_state',slug,D('P2'))
ok("Undo restores original number 2 even after someone joined",r['pos']==2 and s['ins'][1]=='P2' and s['ins'].index('P19')==18,s['ins'][:3])
r=call('anon','drop_out',slug,D('P3'),'P4',expect_err=True);ok("Can't drop out someone else",r[0]=='ERR',r)
call('anon','drop_out',slug,D('P5'),'P5')
cur.execute("update signups set left_at=now()-interval '40 seconds' where name_key='p5' and left_at is not null")
r=call('anon','undo_drop',slug,D('P5'),'P5',expect_err=True);ok("Undo refused after 30 seconds",r[0]=='ERR',r)
# mates
r=call('anon','bring_mate',slug,D('P3'),'Gaz');ok("Mate added",r['status']=='ok')
r=call('anon','bring_mate',slug,D('P3'),'p4');ok("Mate with existing name asks for initial",r['status']=='exists')
r=call('anon','bring_mate',slug,D('P3'),'P4 W');ok("Mate with initial accepted",r['status']=='ok')
r=call('anon','drop_out',slug,D('P3'),'Gaz');ok("Host can remove own mate",'up' in r)
r=call('anon','undo_drop',slug,D('P3'),'Gaz');ok("Host can undo mate removal",r['pos']>0)
r=call('anon','drop_out',slug,D('P6'),'Gaz',expect_err=True);ok("Others can't remove someone's mate",r[0]=='ERR')
# organiser
r=call('authenticated','org_remove',slug,'P7',uid=jack);s=call('anon','get_state',slug,D('P7'))
ok("Organiser kick: no undo for kicked player",s['undo']==[],s['undo'])
r=call('anon','undo_drop',slug,D('P7'),'P7',expect_err=True);ok("Kicked player can't undo",r[0]=='ERR')
call('authenticated','org_block',slug,'P3',uid=jack);s=call('anon','get_state',slug,D('P3'))
ok("Blocked: phone blocked and off sheet with mates",s['phoneBlocked'] and 'P3' not in s['ins'] and 'Gaz' not in s['ins'] and s['me'] is None,s['ins'])
r=call('anon','claim_name',slug,D('P3'),'P8',True,expect_err=True);ok("Blocked phone can't claim other names",r[0]=='ERR',r)
r=call('anon','claim_name',slug,D('new'),'p3',False,expect_err=True);ok("Blocked name can't be re-added",r[0]=='ERR',r)
call('authenticated','org_unblock',slug,'P3',uid=jack);s=call('anon','get_state',slug,D('P3'))
ok("Unblock frees phone",not s['phoneBlocked'])
# teams/paid/settings
call('authenticated','org_team',slug,'P1','b',uid=jack);call('authenticated','org_team',slug,'P20','b',uid=jack)
call('authenticated','org_paid',slug,'P1',True,uid=jack)
s=call('authenticated','get_state',slug,D('jack'),uid=jack)
ok("Team set; bench player can't get a team",s['teams'].get('P1')=='b' and 'P20' not in s['teams'] or s['ins'].index('P20')<18,s['teams'])
call('authenticated','org_settings',slug,json.dumps({'side':2,'sub':'abc'}),uid=jack,expect_err=True)
call('authenticated','org_settings',slug,json.dumps({'side':3,'sort':'12 34 5','acct':'12345678','monzo':'https://monzo.me/jack','t':{'b':{'name':'Yellows','col':'#ff7a1a'},'n':{'col':'#zzzzzz'}}}),uid=jack)
s=call('authenticated','get_state',slug,D('jack'),uid=jack)
ok("Settings validated",s['s']['side']==3 and s['s']['sort']=='' and s['s']['acct']=='12345678' and s['s']['t']['b']['col']=='#ff7a1a' and s['s']['t']['n']['col']=='#121412',s['s'])
ok("Monzo link cleaned to username", s['s']['monzo']=='jack',s['s']['monzo'])
ok("Shrinking clears bench teams/payments",all(s['ins'].index(n)<6 for n in s['teams']) and all(s['ins'].index(n)<6 for n in s['paid']),(s['teams'],s['paid']))
call('authenticated','org_settings',slug,json.dumps({'side':9}),uid=jack)
# claim paid + new week charging
call('anon','claim_paid',slug,D('P4'))
s=call('authenticated','get_state',slug,D('jack'),uid=jack);ok("Says paid visible to organiser",s['claimed'].get('P4'))
call('authenticated','org_new_week',slug,uid=jack)
cur.execute("delete from ledger")
for n in ['P1','P2','P4','P6','P8','P11','P12','P13','P14','P15','P16','P17','P18','P19','P20','P21']:call('anon','join_game',slug,D(n))
call('anon','bring_mate',slug,D('P1'),'Kev')   # 17th
call('anon','bring_mate',slug,D('P2'),'Lou')   # 18th
for n in ['Bench1','Bench2']:call('anon','claim_name',slug,D(n),n,False);call('anon','join_game',slug,D(n))
call('authenticated','org_paid',slug,'P1',True,uid=jack);call('authenticated','org_paid',slug,'P6',True,uid=jack)
call('anon','claim_paid',slug,D('P4'))
call('authenticated','org_new_week',slug,uid=jack)
s=call('authenticated','get_state',slug,D('jack'),uid=jack)
ok("New week: sheet empty, open",s['ins']==[] and s['open'])
ok("Unpaid players charged (incl. 'says paid' not yet ticked), paid not",s['bal'].get('P4')==9 and 'P6' not in s['bal'],s['bal'])
ok("Bench players not charged",'Bench1' not in s['bal'] and 'Bench2' not in s['bal'],s['bal'])
ok("Host pays own unpaid sub plus mate's",s['bal'].get('P2')==18,s['bal'].get('P2'))
cur.execute("select amount from ledger l join players p on p.id=l.player_id where p.name='P1' order by l.id");r=[float(x[0]) for x in cur.fetchall()]
ok("Mate's unpaid sub on host's tab (P1 paid own, owes Kev's)",r==[9.0],r)
call('anon','claim_paid',slug,D('P4'));s=call('authenticated','get_state',slug,D('jack'),uid=jack);ok("Old debt 'says paid'",s['oldClaimed'].get('P4'))
call('authenticated','org_settle',slug,'P4',uid=jack);s=call('authenticated','get_state',slug,D('jack'),uid=jack);ok("Settle clears balance",'P4' not in s['bal'])
s=call('anon','get_state',slug,D('P1'));ok("Player sees own balance only",s['myBal']==9)
# closed week
call('authenticated','org_set_open',slug,False,uid=jack)
r=call('anon','join_game',slug,D('P1'),expect_err=True);ok("Closed week: can't join",r[0]=='ERR')
call('authenticated','org_set_open',slug,True,uid=jack)
# suspension
call('authenticated','owner_organiser_active',st[0]['id'],jack,False,uid=jack)
r=call('authenticated','org_new_week',slug,uid=jack,expect_err=True);ok("Suspended organiser locked out",r[0]=='ERR',r)
call('authenticated','owner_organiser_active',st[0]['id'],jack,True,uid=jack)
call('authenticated','owner_group_active',st[0]['id'],False,uid=jack)
r=call('anon','get_state',slug,D('P1'),expect_err=True);ok("Suspended group shows message to players",r[0]=='ERR' and 'running' in r[1],r)
call('authenticated','owner_group_active',st[0]['id'],True,uid=jack)
ex=call('authenticated','org_export',slug,uid=jack);ok("Export works",len(ex['ledger'])>=3)
# release / switch
call('anon','release_name',slug,D('P9'));r=call('anon','claim_name',slug,D('other'),'P9',True);ok("Released name can be claimed by new phone",r['status']=='ok')
call('authenticated','org_free_name',slug,'P10',uid=jack);r=call('anon','claim_name',slug,D('other2'),'P10',True);ok("Organiser can free a name for a new phone",r['status']=='ok')
# race: last place
call('authenticated','org_new_week',slug,uid=jack)
for i in range(17):call('anon','claim_name',slug,D(f'R{i}'),f'R{i}',False);call('anon','join_game',slug,D(f'R{i}'))
import threading
out={}
def j(n):
    cc=psycopg2.connect(host="localhost",dbname="bibs",user="postgres",password="pw");cc.autocommit=True;k=cc.cursor();k.execute("set role anon")
    k.execute("select public.join_game(%s,%s)",(slug,D(n)));out[n]=k.fetchone()[0]['playing']
ts=[threading.Thread(target=j,args=(n,)) for n in ['P18','P19']];[t.start() for t in ts];[t.join() for t in ts]
ok("Two people tapping for the last place: exactly one gets it",sorted(out.values())==[False,True],out)
for r in res:print(*r)
print(sum(r[0]=='PASS' for r in res),'/',len(res))
