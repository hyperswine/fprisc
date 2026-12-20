# deploy/aws-pos1/allow-my-ip.sol -- SSH is allowed from one address.  When
# yours changes (ssh times out), replace the rule with this machine's:
#
#   ./fpr sol deploy/aws-pos1/allow-my-ip.sol
K = use "kit".

>! st = K.state Unit;
   sg = K.need "SECURITY_GROUP" st "state.env";
   me = "{K.myAddress Unit}/32";
   old = String.words (K.awsMaybe ["ec2","describe-security-group-rules","--filters","Name=group-id,Values={sg}",
                                   "--query","SecurityGroupRules[?!IsEgress && FromPort==`22`].SecurityGroupRuleId"]);
   _ = (if old == [] then "" else K.aws (["ec2","revoke-security-group-ingress","--group-id",sg,"--security-group-rule-ids"] + old));
   _ = K.aws ["ec2","authorize-security-group-ingress","--group-id",sg,"--ip-permissions",
              "IpProtocol=tcp,FromPort=22,ToPort=22,IpRanges=[\{CidrIp={me},Description=operator-ssh}]"];
   print "ssh now allowed from {me}".
