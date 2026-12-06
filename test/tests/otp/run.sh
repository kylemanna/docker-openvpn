#!/bin/bash
set -e

[ -n "${DEBUG+x}" ] && set -x

OVPN_DATA=basic-data-otp
CLIENT=travis-client
IMG=kylemanna/openvpn
OTP_USER=$CLIENT
OTHER_OTP_USER=other-otp-user
CLIENT_DIR="$(readlink -f "$(dirname "$BASH_SOURCE")/../../client")"

# Function to fail
abort() { cat <<< "$@" 1>&2; exit 1; }

ip addr ls
SERV_IP=$(ip -4 -o addr show scope global  | awk '{print $4}' | sed -e 's:/.*::' | head -n1)
# Configure server with two factor authentication
docker run -v $OVPN_DATA:/etc/openvpn --rm $IMG ovpn_genconfig -u udp://$SERV_IP -2

# Ensure auth-gen-token and CN-to-OTP verification are configured (and reneg-sec 0 is not used)
docker run -v $OVPN_DATA:/etc/openvpn --rm $IMG cat /etc/openvpn/openvpn.conf | grep 'auth-gen-token 43200' || abort 'auth-gen-token not set in server config'
docker run -v $OVPN_DATA:/etc/openvpn --rm $IMG cat /etc/openvpn/openvpn.conf | grep 'auth-user-pass-verify /usr/local/bin/ovpn_otp_verify via-file' || abort 'ovpn_otp_verify not set in server config'
if docker run -v $OVPN_DATA:/etc/openvpn --rm $IMG grep -q 'reneg-sec 0' /etc/openvpn/openvpn.conf; then
  abort 'reneg-sec 0 should not be set in server config'
fi

# nopass is insecure
docker run -v $OVPN_DATA:/etc/openvpn --rm -i -e "EASYRSA_BATCH=1" -e "EASYRSA_REQ_CN=Travis-CI Test CA" $IMG ovpn_initpki nopass

docker run -v $OVPN_DATA:/etc/openvpn --rm -i -e "EASYRSA_BATCH=1" $IMG easyrsa build-client-full $CLIENT nopass

# Generate OTP credentials for the user. ovpn_otp_user runs google-authenticator,
# which only renders the scannable QR code to an interactive TTY and (as of
# google-authenticator 1.x) no longer prints the deprecated Google Charts URL.
# CI runs without a TTY, so successful enrollment is verified via the secret key
# and emergency scratch codes below rather than a QR/chart artifact.
docker run -v $OVPN_DATA:/etc/openvpn --rm -i $IMG ovpn_otp_user $OTP_USER | tee $CLIENT_DIR/qrcode.txt
grep 'Your new secret key is:' $CLIENT_DIR/qrcode.txt || abort 'Secret key is missing'
# Extract an emergency code from textual output, grepping for line and trimming spaces
OTP_TOKEN=$(grep -A1 'Your emergency scratch codes are' $CLIENT_DIR/qrcode.txt | tail -1 | tr -d '[[:space:]]')
# Token should be present
if [ -z $OTP_TOKEN ]; then
  abort "QR Emergency Code not detected"
fi

# Also enroll a second OTP user to verify mismatched certificate CN / OTP username is rejected
docker run -v $OVPN_DATA:/etc/openvpn --rm -i $IMG ovpn_otp_user $OTHER_OTP_USER | tee $CLIENT_DIR/qrcode-other.txt
OTHER_OTP_TOKEN=$(grep -A1 'Your emergency scratch codes are' $CLIENT_DIR/qrcode-other.txt | tail -1 | tr -d '[[:space:]]')
if [ -z "$OTHER_OTP_TOKEN" ]; then
  abort "QR Emergency Code for secondary user not detected"
fi

# Override the auth-user-pass directive to use a credentials file
docker run -v $OVPN_DATA:/etc/openvpn --rm $IMG ovpn_getclient $CLIENT | sed 's/auth-user-pass/auth-user-pass \/client\/credentials.txt/' | tee $CLIENT_DIR/config.ovpn

# Ensure reneg-sec 0 is not set in client config when two factor is enabled
if grep -q 'reneg-sec 0' $CLIENT_DIR/config.ovpn; then
  abort 'reneg-sec 0 should not be set in client config'
fi

#
# Fire up the server
#
trap "{ jobs -p | xargs -r kill; wait; }" EXIT
docker run --name "ovpn-test" -v $OVPN_DATA:/etc/openvpn --rm --cap-add=NET_ADMIN $IMG &

for i in $(seq 10); do
    SERV_IP_INTERNAL=$(docker inspect --format '{{ range .NetworkSettings.Networks }}{{ .IPAddress }}{{ end }}' "ovpn-test" 2>/dev/null || true)
    test -n "$SERV_IP_INTERNAL" && break
    sleep 0.1
done
sed -i -e s:$SERV_IP:$SERV_IP_INTERNAL:g $CLIENT_DIR/config.ovpn

#
# Verify that authenticating with another user's valid OTP credential is rejected
echo -e "$OTHER_OTP_USER\n$OTHER_OTP_TOKEN" > $CLIENT_DIR/credentials.txt
if docker run --rm --cap-add=NET_ADMIN --volume $CLIENT_DIR:/client -e DEBUG $IMG /client/wait-for-connect.sh; then
  abort "Client authenticated with mismatched OTP username"
fi

# Now authenticate with matching certificate CN and OTP username
echo -e "$OTP_USER\n$OTP_TOKEN" > $CLIENT_DIR/credentials.txt
docker run --rm --cap-add=NET_ADMIN --volume $CLIENT_DIR:/client -e DEBUG $IMG /client/wait-for-connect.sh

#
# Celebrate
#
cat <<EOF
 ___________
< it worked >
 -----------
        \   ^__^
         \  (oo)\_______
            (__)\       )\/\\
                ||----w |
                ||     ||
EOF
