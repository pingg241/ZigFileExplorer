# 端到端测试用的 SFTP 服务器（paramiko），只听 127.0.0.1。
#
#   python ci/sftp-server.py <根文件夹> <端口> <就绪标记文件>
#
# 启动时：
#   - 生成一把临时的 ed25519 主机密钥，把 “[127.0.0.1]:端口 ssh-ed25519 …” 写进 %USERPROFILE%\.ssh\known_hosts，
#     zfe 连上来不会弹“确认服务器”
#   - 生成一把不加密码的 ed25519 用户密钥写到 %USERPROFILE%\.ssh\id_ed25519（OpenSSH 格式），zfe 会自动拿它登录；
#     服务器只认这把钥匙、用户名 zfe
#   - 都准备好以后写就绪标记文件，然后一直服务到被结束
# 日志写在就绪标记文件旁边的 sftp-server.log。
import logging, os, posixpath, socket, sys, threading

import paramiko
from cryptography.hazmat.primitives import serialization as S
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from paramiko import (AUTH_FAILED, AUTH_SUCCESSFUL, OPEN_SUCCEEDED, SFTP_OK, ServerInterface, SFTPAttributes,
                      SFTPHandle, SFTPServer, SFTPServerInterface)

ROOT, PORT, READY = os.path.abspath(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
logging.basicConfig(filename=os.path.join(os.path.dirname(os.path.abspath(READY)), 'sftp-server.log'), level=logging.INFO,
                    format='%(asctime)s %(name)s %(message)s')
log = logging.getLogger('sftp-server')
BINARY = getattr(os, 'O_BINARY', 0)


def openssh_private(k):
    return k.private_bytes(S.Encoding.PEM, S.PrivateFormat.OpenSSH, S.NoEncryption())


def openssh_public(k):
    return k.public_key().public_bytes(S.Encoding.OpenSSH, S.PublicFormat.OpenSSH).decode()


ssh_dir = os.path.join(os.path.expanduser('~'), '.ssh')
os.makedirs(ssh_dir, exist_ok=True)
host_raw = Ed25519PrivateKey.generate()
host_key = paramiko.Ed25519Key.from_private_key(__import__('io').StringIO(openssh_private(host_raw).decode()))
with open(os.path.join(ssh_dir, 'known_hosts'), 'a', newline='\n') as f:
    f.write(f'[127.0.0.1]:{PORT} {openssh_public(host_raw)}\n')
user_raw = Ed25519PrivateKey.generate()
with open(os.path.join(ssh_dir, 'id_ed25519'), 'wb') as f:
    f.write(openssh_private(user_raw))
USER_KEY = openssh_public(user_raw).split()[1]


class Handle(SFTPHandle):
    def stat(self):
        return SFTPAttributes.from_stat(os.fstat(self.readfile.fileno()))

    def chattr(self, attr):
        if attr.st_mtime is not None:
            os.utime(self.filename, (attr.st_atime or attr.st_mtime, attr.st_mtime))
        return SFTP_OK


class Fs(SFTPServerInterface):
    def _p(self, p):
        return os.path.join(ROOT, posixpath.normpath('/' + p).lstrip('/'))

    def canonicalize(self, p):
        return posixpath.normpath('/' + p) if p not in ('', '.') else '/'

    def list_folder(self, p):
        try:
            out = []
            for n in os.listdir(self._p(p)):
                a = SFTPAttributes.from_stat(os.stat(os.path.join(self._p(p), n)))
                a.filename = n
                out.append(a)
            return out
        except OSError as e:
            return SFTPServer.convert_errno(e.errno)

    def stat(self, p):
        try:
            return SFTPAttributes.from_stat(os.stat(self._p(p)))
        except OSError as e:
            return SFTPServer.convert_errno(e.errno)

    lstat = stat

    def open(self, p, flags, attr):
        fp = self._p(p)
        try:
            fd = os.open(fp, flags | BINARY, 0o644)
        except OSError as e:
            return SFTPServer.convert_errno(e.errno)
        mode = 'wb' if flags & os.O_WRONLY else 'r+b' if flags & os.O_RDWR else 'rb'
        f = os.fdopen(fd, mode)
        h = Handle(flags)
        h.filename, h.readfile, h.writefile = fp, f, f
        return h

    def _do(self, fn, *a):
        try:
            fn(*a)
            return SFTP_OK
        except OSError as e:
            return SFTPServer.convert_errno(e.errno)

    def remove(self, p): return self._do(os.remove, self._p(p))
    def rename(self, a, b): return self._do(os.rename, self._p(a), self._p(b))
    def posix_rename(self, a, b): return self._do(os.replace, self._p(a), self._p(b))
    def mkdir(self, p, attr): return self._do(os.mkdir, self._p(p))
    def rmdir(self, p): return self._do(os.rmdir, self._p(p))

    def chattr(self, p, attr):
        if attr.st_mtime is not None:
            return self._do(os.utime, self._p(p), (attr.st_atime or attr.st_mtime, attr.st_mtime))
        return SFTP_OK


class Srv(ServerInterface):
    def get_allowed_auths(self, u): return 'publickey'

    def check_auth_publickey(self, u, key):
        ok = u == 'zfe' and key.get_name() == 'ssh-ed25519' and key.get_base64() == USER_KEY
        log.info('publickey %s %s -> %s', u, key.get_name(), ok)
        return AUTH_SUCCESSFUL if ok else AUTH_FAILED

    def check_channel_request(self, kind, cid): return OPEN_SUCCEEDED


def serve(conn):
    t = paramiko.Transport(conn)
    t.add_server_key(host_key)
    t.set_subsystem_handler('sftp', SFTPServer, Fs)
    try:
        t.start_server(server=Srv())
        while t.is_active():
            t.join(1)
    except Exception:
        log.exception('connection failed')


ls = socket.socket()
ls.bind(('127.0.0.1', PORT))
ls.listen(8)
open(READY, 'w').write('ready')
log.info('listening on %d, root %s', PORT, ROOT)
while True:
    c, _ = ls.accept()
    threading.Thread(target=serve, args=(c,), daemon=True).start()
