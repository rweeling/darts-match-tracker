# syntax=docker/dockerfile:1
FROM python:3.12-alpine AS gitinfo
RUN apk add --no-cache git
WORKDIR /src
COPY . .
RUN VERSION=$(cat VERSION 2>/dev/null || echo '0.0.0') && \
    COMMIT=$(git log -1 --format='%h' 2>/dev/null || echo unknown) && \
    DATE=$(git log -1 --format='%ad' --date=format:'%Y-%m-%d' 2>/dev/null || echo unknown) && \
    printf '{"version":"%s","commit":"%s","date":"%s"}' "$VERSION" "$COMMIT" "$DATE" > /version.json

FROM python:3.12-alpine
WORKDIR /app
RUN adduser -D webuser && mkdir -p /data && chown webuser:webuser /data
COPY darts_schedule_web.html /app/index.html
COPY darts_display.html /app/display.html
COPY manifest.json /app/manifest.json
COPY favicon.svg /app/favicon.svg
COPY --from=gitinfo /version.json /app/version.json
COPY <<'PY' /app/server.py
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json, os, shutil, hmac, hashlib, re, sys, time, threading, secrets

DATA='/data/state.json'
EDITOR_PASSWORD=os.environ.get('EDITOR_PASSWORD','').strip()
if not EDITOR_PASSWORD:
    sys.exit('EDITOR_PASSWORD must be set. Start the container with -e EDITOR_PASSWORD=yourpassword.')
SECURE_COOKIES=os.environ.get('SECURE_COOKIES','').strip().lower() in ('1','true','yes')
MAX_LOGIN_BODY=8*1024
MAX_STATE_BODY=2*1024*1024
LOGIN_MAX_ATTEMPTS=5
LOGIN_LOCKOUT_SECONDS=300
LOGIN_ATTEMPTS={}
LOGIN_LOCK=threading.Lock()
def login_rate_limited(ip):
    now=time.time()
    with LOGIN_LOCK:
        if len(LOGIN_ATTEMPTS)>1000:
            for k,v in list(LOGIN_ATTEMPTS.items()):
                if v['locked_until']<now and v['fails']==0: del LOGIN_ATTEMPTS[k]
        entry=LOGIN_ATTEMPTS.get(ip)
        if entry and entry['locked_until']>now: return entry['locked_until']-now
    return 0
def login_record_failure(ip):
    now=time.time()
    with LOGIN_LOCK:
        entry=LOGIN_ATTEMPTS.setdefault(ip,{'fails':0,'locked_until':0.0})
        entry['fails']+=1
        if entry['fails']>=LOGIN_MAX_ATTEMPTS:
            entry['locked_until']=now+LOGIN_LOCKOUT_SECONDS
            entry['fails']=0
def login_record_success(ip):
    with LOGIN_LOCK:
        LOGIN_ATTEMPTS.pop(ip,None)
MATCH_ID_RE=re.compile(r'^\d+-\d+$')
def seed_order(n):
    if n==1: return [1]
    h=seed_order(n//2)
    out=[]
    for s in h:
        out.append(s); out.append(n+1-s)
    return out
def next_pow2(n):
    p=1
    while p<n: p*=2
    return p
def prev_pow2(n):
    p=1
    while p*2<=n: p*=2
    return p
def round_name_for_size(sz):
    return 'final' if sz==2 else 'sf' if sz==4 else 'qf' if sz==8 else f'r{sz}'
def bracket_round_names(pc):
    bs=next_pow2(2*pc)
    names=[]
    sz=bs
    while sz>=2:
        names.append(round_name_for_size(sz)); sz//=2
    return names
def elim_round_names(n):
    if n<=2: return ['final']
    if n==next_pow2(n):
        names=[]
        sz=n
        while sz>=2:
            names.append(round_name_for_size(sz)); sz//=2
        return names
    m=(n+1)//2
    p=prev_pow2(m)
    names=[f'r{n}'] if p==m else [f'r{n}','prelim']
    sz=p
    while sz>=2:
        names.append(round_name_for_size(sz)); sz//=2
    return names
def elim_result_keys_for(n):
    names=elim_round_names(n)
    non_final=names[:-1]
    keys=set()
    if non_final:
        if n==next_pow2(n):
            for i in range(n//2): keys.add(f'{non_final[0]}-{i}')
            num_prev=n//2
            start=1
        else:
            half=n//2
            m=(n+1)//2
            for i in range(half): keys.add(f'{non_final[0]}-{i}')
            p=prev_pow2(m)
            if p==m:
                num_prev=m
                start=1
            else:
                for j in range(m-p): keys.add(f'{non_final[1]}-{j}')
                num_prev=p
                start=2
        for r in range(start,len(non_final)):
            num_cur=num_prev//2
            for j in range(num_cur): keys.add(f'{non_final[r]}-{j}')
            num_prev=num_cur
    keys.add('final')
    return keys
def cross_keys_for(pool_count):
    if pool_count==1: return set()
    if pool_count==2: return {'sf-0','sf-1','final'}
    if pool_count==4: return {'qf-0','qf-1','qf-2','qf-3','sf-0','sf-1','final'}
    bs=next_pow2(2*pool_count)
    n=2*pool_count
    order=seed_order(bs)
    names=bracket_round_names(pool_count)
    non_final=names[:-1]
    keys=set()
    r0name=non_final[0]
    for i in range(bs//2):
        if order[2*i]<=n and order[2*i+1]<=n: keys.add(f'{r0name}-{i}')
    num_prev=bs//2
    for r in range(1,len(non_final)):
        num_cur=num_prev//2
        for j in range(num_cur): keys.add(f'{non_final[r]}-{j}')
        num_prev=num_cur
    keys.add('final')
    return keys
SESSIONS={}
SESSIONS_LOCK=threading.Lock()
SESSION_MAX_AGE=15552000
def issue_session():
    now=time.time()
    with SESSIONS_LOCK:
        if len(SESSIONS)>10000:
            for k,v in list(SESSIONS.items()):
                if v<now: del SESSIONS[k]
        token=secrets.token_hex(32)
        SESSIONS[token]=now+SESSION_MAX_AGE
    return token
def revoke_session(handler):
    token=get_cookie(handler,'session')
    if token:
        with SESSIONS_LOCK: SESSIONS.pop(token,None)
def get_cookie(handler,name):
    for part in handler.headers.get('Cookie','').split(';'):
        part=part.strip()
        if part.startswith(name+'='): return part[len(name)+1:]
    return None
def is_authed(handler):
    token=get_cookie(handler,'session')
    if not token: return False
    with SESSIONS_LOCK: exp=SESSIONS.get(token)
    return bool(exp) and exp>time.time()
def default_pool(size):
    return {'names':[f'Player {i}' for i in range(1,size+1)],'results':{},'bullOrder':{}}
def default_elim(size):
    return {'names':[f'Player {i}' for i in range(1,size+1)],'order':list(range(size)),'results':{},'drawn':False}
def default_state():
    return {'poolCount':1,'pools':[default_pool(4)],'cross':{},'date':'','history':[],'tally180':{},'finishes':[],'tally180Baseline':{},'finishesBaseline':0,'format':'pools','elimSize':4,'elim':default_elim(4)}
def migrate(data):
    if not isinstance(data,dict): return default_state()
    if 'pools' in data:
        data.setdefault('tally180',{})
        data.setdefault('finishes',[])
        data.setdefault('tally180Baseline',{})
        data.setdefault('finishesBaseline',0)
        data.setdefault('format','pools')
        data.setdefault('elimSize',4)
        data.setdefault('elim',default_elim(4))
        elim=data.get('elim')
        if isinstance(elim,dict):
            elim.setdefault('drawn',True)
            size=data.get('elimSize',4)
            if not isinstance(size,int) or size<2 or size>64: size=4
            results=elim.get('results')
            if isinstance(results,dict):
                allowed=elim_result_keys_for(size)
                elim['results']={k:v for k,v in results.items() if k in allowed}
        return data
    return {'poolCount':1,'pools':[{'names':data.get('names',[]),'results':data.get('results',{}),'bullOrder':data.get('bullOrder',{})}],'cross':{},'date':data.get('date',''),'history':data.get('history',[]),'tally180':{},'finishes':[],'tally180Baseline':{},'finishesBaseline':0,'format':'pools','elimSize':4,'elim':default_elim(4)}
def load():
    if not os.path.exists(DATA): return default_state()
    with open(DATA,encoding='utf-8') as f: return migrate(json.load(f))
def validate_bull_order(bo,size):
    if not isinstance(bo,dict) or len(bo)>20: raise ValueError('Invalid bull-off data.')
    for k,v in bo.items():
        if not isinstance(k,str) or len(k)>40: raise ValueError('Invalid bull-off key.')
        if not isinstance(v,list) or len(v)>size: raise ValueError('Invalid bull-off order.')
        for x in v:
            if x!='' and not (isinstance(x,int) and not isinstance(x,bool) and 0<=x<size): raise ValueError('Invalid bull-off player.')
def validate_pool_results(results,size,allow_bracket):
    if not isinstance(results,dict): raise ValueError('Invalid match results.')
    allowed_keys={'semi-0','semi-1','final'} if allow_bracket else set()
    for k,v in results.items():
        if not isinstance(k,str): raise ValueError('Invalid match result.')
        if not (MATCH_ID_RE.match(k) or k in allowed_keys): raise ValueError('Invalid match result.')
        if MATCH_ID_RE.match(k):
            a,b=(int(x) for x in k.split('-'))
            if not (0<=a<size and 0<=b<size and a<b): raise ValueError('Invalid match result.')
        if not (isinstance(v,int) and not isinstance(v,bool) and 0<=v<size): raise ValueError('Invalid winner.')
def validate_cross(cross,pool_count,sizes):
    if not isinstance(cross,dict): raise ValueError('Invalid cross-final data.')
    allowed=cross_keys_for(pool_count)
    for k,v in cross.items():
        if k not in allowed: raise ValueError('Invalid cross-final key.')
        if not isinstance(v,str): raise ValueError('Invalid cross-final winner.')
        parts=v.split(':')
        if len(parts)!=2 or not all(p.isdigit() for p in parts): raise ValueError('Invalid cross-final winner.')
        p,i=int(parts[0]),int(parts[1])
        if not (0<=p<pool_count and 0<=i<sizes[p]): raise ValueError('Invalid cross-final winner.')
def validate_elim(elim,elim_size):
    if not isinstance(elim,dict): raise ValueError('Invalid elimination data.')
    names=elim.get('names',[])
    if not isinstance(names,list) or len(names)!=elim_size or any(not isinstance(x,str) or len(x)>36 for x in names): raise ValueError('Enter a valid name for each player (36 characters max).')
    order=elim.get('order',[])
    if not isinstance(order,list) or sorted(order)!=list(range(elim_size)): raise ValueError('Invalid elimination draw order.')
    results=elim.get('results',{})
    if not isinstance(results,dict) or len(results)>2*elim_size: raise ValueError('Invalid elimination results.')
    allowed=elim_result_keys_for(elim_size)
    for k,v in results.items():
        if k not in allowed: raise ValueError('Invalid elimination match key.')
        if not (isinstance(v,int) and not isinstance(v,bool) and 0<=v<elim_size): raise ValueError('Invalid elimination winner.')
    if not isinstance(elim.get('drawn',False),bool): raise ValueError('Invalid elimination draw flag.')
def validate_tally180(tally):
    if not isinstance(tally,dict) or len(tally)>200: raise ValueError('Invalid 180 tally.')
    for k,v in tally.items():
        if not isinstance(k,str) or not k or len(k)>36: raise ValueError('Invalid player name for 180 tally.')
        if not (isinstance(v,int) and not isinstance(v,bool) and 0<=v<=100000): raise ValueError('Invalid 180 count.')
IMPOSSIBLE_FINISHES={159,162,163,165,166,168,169}
def validate_finishes(finishes):
    if not isinstance(finishes,list) or len(finishes)>2000: raise ValueError('Invalid list of high finishes.')
    for e in finishes:
        if not isinstance(e,dict): raise ValueError('Invalid high finish.')
        if not isinstance(e.get('date',''),str) or len(e.get('date',''))>20: raise ValueError('Invalid date for high finish.')
        if not isinstance(e.get('player',''),str) or not e.get('player','') or len(e.get('player',''))>36: raise ValueError('Invalid player name for high finish.')
        score=e.get('score')
        if not (isinstance(score,int) and not isinstance(score,bool) and 50<=score<=170 and score not in IMPOSSIBLE_FINISHES): raise ValueError('Invalid high finish: not a possible 3-dart checkout from 50-170.')
def save(state):
    pool_count=int(state.get('poolCount',1))
    if pool_count not in (1,2,4,6,8,10): raise ValueError('Number of pools must be 1, 2, 4, 6, 8, or 10.')
    pools_in=state.get('pools',[])
    if not isinstance(pools_in,list) or len(pools_in)!=pool_count: raise ValueError('Invalid number of pools.')
    pools=[]
    sizes=[]
    for pl in pools_in:
        if not isinstance(pl,dict): raise ValueError('Invalid pool.')
        names=pl.get('names',[])
        if not isinstance(names,list) or len(names) not in range(4,9) or any(not isinstance(x,str) or len(x)>36 for x in names): raise ValueError('Enter a valid name for each player (36 characters max).')
        size=len(names)
        results=pl.get('results',{})
        validate_pool_results(results,size,pool_count==1)
        bull_order=pl.get('bullOrder',{})
        validate_bull_order(bull_order,size)
        pools.append({'names':names,'results':results,'bullOrder':bull_order})
        sizes.append(size)
    cross=state.get('cross',{})
    validate_cross(cross,pool_count,sizes)
    date=state.get('date','')
    if not isinstance(date,str) or len(date)>20: raise ValueError('Invalid date.')
    history=state.get('history',[])
    if not isinstance(history,list) or len(history)>1000: raise ValueError('Invalid history.')
    for h in history:
        if not isinstance(h,dict): raise ValueError('Invalid history item.')
        if not isinstance(h.get('date',''),str) or len(h.get('date',''))>20: raise ValueError('Invalid date in history.')
        if not isinstance(h.get('champion',''),str) or len(h.get('champion',''))>36: raise ValueError('Invalid champion in history.')
        if not isinstance(h.get('runnerUp',''),str) or len(h.get('runnerUp',''))>36: raise ValueError('Invalid runner-up in history.')
        sz=h.get('size',4)
        if isinstance(sz,bool) or not isinstance(sz,int) or not (2<=sz<=64): raise ValueError('Invalid pool size in history.')
    tally180=state.get('tally180',{})
    validate_tally180(tally180)
    finishes=state.get('finishes',[])
    validate_finishes(finishes)
    tally180_baseline=state.get('tally180Baseline',{})
    validate_tally180(tally180_baseline)
    finishes_baseline=state.get('finishesBaseline',0)
    if not (isinstance(finishes_baseline,int) and not isinstance(finishes_baseline,bool) and 0<=finishes_baseline<=len(finishes)): raise ValueError('Invalid finishes baseline.')
    fmt=state.get('format','pools')
    if fmt not in ('pools','elim'): raise ValueError('Invalid tournament format.')
    elim_size=int(state.get('elimSize',4))
    if elim_size<2 or elim_size>64: raise ValueError('Elimination player count must be from 2 to 64.')
    elim=state.get('elim',default_elim(elim_size))
    validate_elim(elim,elim_size)
    clean={'poolCount':pool_count,'pools':pools,'cross':cross,'date':date,'history':history,'tally180':tally180,'finishes':finishes,'tally180Baseline':tally180_baseline,'finishesBaseline':finishes_baseline,'format':fmt,'elimSize':elim_size,'elim':elim}
    if os.path.exists(DATA):
        try: shutil.copyfile(DATA,DATA+'.bak')
        except OSError: pass
    tmp=DATA+'.tmp'
    with open(tmp,'w',encoding='utf-8') as f: json.dump(clean,f,ensure_ascii=False)
    os.replace(tmp,DATA)
    return clean
class Handler(BaseHTTPRequestHandler):
    def reply(self,status,obj,ctype='application/json; charset=utf-8',extra_headers=None):
        body=obj if isinstance(obj,bytes) else json.dumps(obj,ensure_ascii=False).encode()
        self.send_response(status);self.send_header('Content-Type',ctype);self.send_header('Content-Length',str(len(body)));self.send_header('X-Content-Type-Options','nosniff')
        self.send_header('X-Frame-Options','DENY');self.send_header('Referrer-Policy','no-referrer')
        self.send_header('Content-Security-Policy',"default-src 'none'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'")
        for k,v in (extra_headers or {}).items(): self.send_header(k,v)
        self.end_headers();self.wfile.write(body)
    def do_GET(self):
        path=self.path.split('?',1)[0]
        if path=='/' or path=='/index.html':
            with open('/app/index.html','rb') as f: return self.reply(200,f.read(),'text/html; charset=utf-8')
        if path=='/display' or path=='/display.html':
            with open('/app/display.html','rb') as f: return self.reply(200,f.read(),'text/html; charset=utf-8')
        if path=='/manifest.json':
            with open('/app/manifest.json','rb') as f: return self.reply(200,f.read(),'application/manifest+json')
        if path=='/favicon.svg':
            with open('/app/favicon.svg','rb') as f: return self.reply(200,f.read(),'image/svg+xml')
        if path=='/api/state': return self.reply(200,load())
        if path=='/api/version':
            try:
                with open('/app/version.json','rb') as f: return self.reply(200,f.read())
            except OSError: return self.reply(200,{'commit':'unknown','date':'unknown'})
        if path=='/api/auth': return self.reply(200,{'authed':is_authed(self),'loginRequired':True})
        return self.reply(404,{'error':'Not found'})
    def do_POST(self):
        if self.path=='/api/login':
            ip=self.client_address[0]
            retry_after=login_rate_limited(ip)
            if retry_after>0: return self.reply(429,{'error':f'Too many attempts. Try again in {int(retry_after)+1}s.'})
            length=int(self.headers.get('Content-Length','0') or '0')
            if length<0 or length>MAX_LOGIN_BODY: return self.reply(413,{'error':'Request body too large.'})
            try: body=json.loads(self.rfile.read(length))
            except json.JSONDecodeError: return self.reply(400,{'error':'Invalid request'})
            password=str(body.get('password',''))
            if hmac.compare_digest(password,EDITOR_PASSWORD):
                login_record_success(ip)
                cookie=f'session={issue_session()}; Path=/; HttpOnly; SameSite=Strict; Max-Age={SESSION_MAX_AGE}'+('; Secure' if SECURE_COOKIES else '')
                return self.reply(200,{'authed':True},extra_headers={'Set-Cookie':cookie})
            login_record_failure(ip)
            return self.reply(401,{'error':'Incorrect password'})
        if self.path=='/api/logout':
            revoke_session(self)
            cookie='session=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0'+('; Secure' if SECURE_COOKIES else '')
            return self.reply(200,{'authed':False},extra_headers={'Set-Cookie':cookie})
        return self.reply(404,{'error':'Not found'})
    def do_PUT(self):
        if self.path!='/api/state': return self.reply(404,{'error':'Not found'})
        if not is_authed(self): return self.reply(401,{'error':'Log in to edit.'})
        length=int(self.headers.get('Content-Length','0') or '0')
        if length<0 or length>MAX_STATE_BODY: return self.reply(413,{'error':'Request body too large.'})
        try:
            state=json.loads(self.rfile.read(length))
            return self.reply(200,save(state))
        except (ValueError,TypeError,KeyError,json.JSONDecodeError) as e: return self.reply(400,{'error':str(e) or 'Invalid state'})
    def log_message(self,*args): pass
ThreadingHTTPServer(('0.0.0.0',8080),Handler).serve_forever()
PY
EXPOSE 8080
VOLUME ["/data"]
USER webuser
CMD ["python", "/app/server.py"]

