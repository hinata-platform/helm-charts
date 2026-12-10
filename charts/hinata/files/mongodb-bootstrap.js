// Runs through the localhost connection of the MongoDB pod (see mongodb-run.sh).
//
// 1. Starts the replica set with this pod as its only member.
// 2. Creates the administrator "root" while no user exists yet (the localhost
//    exception allows exactly that).
// 3. Signs in as root and creates the X.509 user of the Hinata server in
//    $external, if it is missing.
const rsName = process.env.HINATA_RS_NAME;
const host = process.env.HINATA_RS_HOST;
const appUser = process.env.HINATA_APP_SUBJECT;
const rootPassword = process.env.MONGO_ROOT_PASSWORD;
const admin = db.getSiblingDB('admin');

function signIn() {
  try {
    return admin.auth('root', rootPassword).ok === 1;
  } catch (e) {
    return false;
  }
}

function ensureReplicaSet() {
  if (db.hello().setName) return;
  print('hinata: starting replica set ' + rsName + ' with member ' + host);
  rs.initiate({ _id: rsName, members: [{ _id: 0, host: host }] });
}

function waitForPrimary() {
  for (let i = 0; i < 120; i++) {
    if (db.hello().isWritablePrimary) return;
    sleep(1000);
  }
  throw new Error('hinata: the replica set has no primary after two minutes');
}

let signedIn = signIn();
if (!signedIn) {
  ensureReplicaSet();
  waitForPrimary();
  try {
    admin.createUser({ user: 'root', pwd: rootPassword, roles: [{ role: 'root', db: 'admin' }] });
    print('hinata: created the administrator root');
  } catch (e) {
    throw new Error(
      'hinata: cannot sign in as root and cannot create it (' + e.message + '). ' +
      'Does root-password in the certificate Secret still match the database?');
  }
  signedIn = signIn();
  if (!signedIn) throw new Error('hinata: signing in as root failed right after creating it');
}

ensureReplicaSet();
waitForPrimary();

const external = db.getSiblingDB('$external');
if (external.getUser(appUser)) {
  print('hinata: X.509 user present: ' + appUser);
} else {
  external.createUser({
    user: appUser,
    roles: [
      { role: 'readWrite', db: 'hinata' },
      { role: 'dbAdmin', db: 'hinata' },
    ],
  });
  print('hinata: created X.509 user: ' + appUser);
}
