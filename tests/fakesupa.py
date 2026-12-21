# Local stand-in for Supabase's REST + auth API, backed by the local Postgres copy.
import json,re,sys,uuid,threading,psycopg2,os
from http.server import ThreadingHTTPServer,BaseHTTPRequestHandler
from urllib.parse import urlparse,parse_qs
ROOT='/home/claude/bibs-repo';PORT=int(sys.argv[1]) if len(sys.argv)>1 else 8765
PW={}
def conn():
    c=psycopg2.connect(host="localhost",dbname="bibs",user="postgres",password="pw");c.autocommit=True;return c
def session(uid,email):return {"access_token":uid,"refresh_token":uid,"expires_in":3600,"token_type":"bearer","user":{"id":uid,"email":email}}
class H(BaseHTTPRequestHandler):
    def log_message(self,*a):pass
    def cors(self):
        self.send_header('Access-Control-Allow-Origin','*');self.send_header('Access-Control-Allow-Headers','*');self.send_header('Access-Control-Allow-Methods','GET,POST,PUT,OPTIONS')
    def out(self,code,obj=None,ctype='application/json',raw=None):
        body=raw if raw is not None else (b'' if obj is None else json.dumps(obj).encode())
        self.send_response(code);self.cors();self.send_header('Content-Type',ctype);self.send_header('Content-Length',str(len(body)));self.end_headers();self.wfile.write(body)
    def do_OPTIONS(self):self.out(204)
    def do_GET(self):
        p=urlparse(self.path).path.lstrip('/') or 'index.html'
        f=os.path.join(ROOT,p)
        if not os.path.isfile(f):return self.out(404,{"message":"nf"})
        data=open(f,'rb').read()
        if p=='index.html':data=data.replace(b'<script>\n{',b'<script>window.BIBS_CFG={url:"http://localhost:%d",key:"test"}</script><script>\n{'%PORT,1)
        ct={'html':'text/html','json':'application/json','svg':'image/svg+xml','png':'image/png'}.get(p.rsplit('.',1)[-1],'text/plain')
        self.out(200,raw=data,ctype=ct)
    def body(self):
        n=int(self.headers.get('Content-Length') or 0);t=self.rfile.read(n) if n else b''
        return json.loads(t) if t else {}
    def uid(self):
        a=self.headers.get('Authorization','')
        return a[7:] if a.startswith('Bearer ') else None
    def do_PUT(self):self.out(200,{"id":self.uid(),"email":""})
    def do_POST(self):
        u=urlparse(self.path);q=parse_qs(u.query);b=self.body()
        if u.path=='/auth/v1/signup':
            c=conn();k=c.cursor();k.execute("select id from auth.users where email=%s",(b['email'],))
            if k.fetchone():return self.out(422,{"msg":"User already registered"})
            if len(b.get('password',''))<8:return self.out(422,{"msg":"Password should be at least 8 characters"})
            k.execute("insert into auth.users(email) values(%s) returning id",(b['email'],));uid=str(k.fetchone()[0]);PW[b['email']]=b['password']
            return self.out(200,session(uid,b['email']))
        if u.path=='/auth/v1/token':
            if q.get('grant_type')==['password']:
                c=conn();k=c.cursor();k.execute("select id from auth.users where email=%s",(b['email'],));r=k.fetchone()
                if not r or PW.get(b['email'])!=b['password']:return self.out(400,{"error_description":"Invalid login credentials"})
                return self.out(200,session(str(r[0]),b['email']))
            return self.out(200,session(b['refresh_token'],''))
        if u.path in('/auth/v1/logout','/auth/v1/recover'):return self.out(200,{})
        m=re.match(r'^/rest/v1/rpc/(\w+)$',u.path)
        if m:
            fn=m.group(1);uid=self.uid();c=conn();k=c.cursor()
            try:
                k.execute("select set_config('request.jwt.claim.sub',%s,false)",(uid or '',))
                k.execute("set role "+("authenticated" if uid else "anon"))
                args=[(n,json.dumps(v) if isinstance(v,(dict,list)) else v) for n,v in b.items()]
                k.execute(f"select public.{fn}({','.join(f'{n} => %s' for n,_ in args)})",[v for _,v in args])
                r=k.fetchone()[0]
                return self.out(200,r) if r is not None else self.out(204)
            except psycopg2.Error as e:
                msg=(e.diag.message_primary or str(e)).split('\n')[0]
                code=403 if 'permission denied' in msg else 400
                return self.out(code,{"message":msg,"code":e.pgcode})
            finally:c.close()
        self.out(404,{"message":"not found"})
ThreadingHTTPServer(('127.0.0.1',PORT),H).serve_forever()
