# deploy/aws-pos1/provision.sol -- the AWS resources for POS v1, found or made.
# Run from the fprisc checkout (signed in: aws login --profile fprisc):
#
#   ./fpr sol deploy/aws-pos1/provision.sol
#
# Idempotent: each resource is looked up by its Name tag (or name) first and
# made only when missing, so a second run changes nothing and writes the same
# deploy/aws-pos1/state.env (instance, security group, Elastic IP, address,
# key, the sslip.io name).  EXTRA_HOSTS already in state.env is kept.
# Settings: AWS_PROFILE (fprisc), REGION (ap-southeast-2), NAME (pos1),
# TYPE (t4g.small), KEY (pos1-key), KEYFILE (~/.ssh/KEY.pem), SSH_CIDR (this
# machine's address /32).  New AWS experience: everything in the project's Region.
K = use "kit".
B = use "../../sol/lib/build".
P = use "../../sol/lib/proc".

name u = B.setting "NAME" "pos1".
tags kind = "ResourceType={kind},Tags=[\{Key=Name,Value={name Unit}},\{Key=app,Value=pos1}]".

keyPair keyName keyFile =
  have = K.awsMaybe ["ec2","describe-key-pairs","--key-names",keyName,"--query","KeyPairs[0].KeyName"];
  if have != "" then Unit else makeKey keyName keyFile.
makeKey keyName keyFile =
    material = K.aws ["ec2","create-key-pair","--key-name",keyName,"--key-type","ed25519",
                      "--tag-specifications",tags "key-pair","--query","KeyMaterial"];
    # the private half only ever lives in ~/.ssh, mode 0600 from the start, over stdin
    _ = unwrap (P.output (Proc.runNow (P.withStdin (material + "\n") (P.spec ["install","-m","0600","/dev/stdin",keyFile]))));
    print "key pair {keyName} -> {keyFile}".

defaultVpc u = K.aws ["ec2","describe-vpcs","--filters","Name=isDefault,Values=true","--query","Vpcs[0].VpcId"].

securityGroup vpc cidr =
  found = K.awsMaybe ["ec2","describe-security-groups","--filters","Name=group-name,Values={name Unit}-web","Name=vpc-id,Values={vpc}",
                      "--query","SecurityGroups[0].GroupId"];
  if found != "" then found else makeGroup vpc cidr.
makeGroup vpc cidr =
    sg = K.aws ["ec2","create-security-group","--group-name","{name Unit}-web","--vpc-id",vpc,
                "--description","POS v1: HTTP/HTTPS from anywhere, SSH from the operator",
                "--tag-specifications",tags "security-group","--query","GroupId"];
    _ = K.aws ["ec2","authorize-security-group-ingress","--group-id",sg,"--ip-permissions",
               "IpProtocol=tcp,FromPort=80,ToPort=80,IpRanges=[\{CidrIp=0.0.0.0/0,Description=http-acme}]",
               "IpProtocol=tcp,FromPort=443,ToPort=443,IpRanges=[\{CidrIp=0.0.0.0/0,Description=https}]",
               "IpProtocol=udp,FromPort=443,ToPort=443,IpRanges=[\{CidrIp=0.0.0.0/0,Description=http3}]",
               "IpProtocol=tcp,FromPort=22,ToPort=22,IpRanges=[\{CidrIp={cidr},Description=operator-ssh}]"];
    _ = print "security group {sg} (ssh from {cidr})";
    sg.

instance keyName sg =
  found = K.awsMaybe ["ec2","describe-instances","--filters","Name=tag:Name,Values={name Unit}",
                      "Name=instance-state-name,Values=pending,running,stopping,stopped",
                      "--query","Reservations[0].Instances[0].InstanceId"];
  if found != "" then found else makeInstance keyName sg.
makeInstance keyName sg =
    ami = K.aws ["ssm","get-parameter","--name","/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64","--query","Parameter.Value"];
    iid = K.aws ["ec2","run-instances","--image-id",ami,"--instance-type",B.setting "TYPE" "t4g.small","--key-name",keyName,
                 "--security-group-ids",sg,"--credit-specification","CpuCredits=standard",
                 "--metadata-options","HttpTokens=required,HttpEndpoint=enabled,HttpPutResponseHopLimit=1",
                 "--block-device-mappings","DeviceName=/dev/xvda,Ebs=\{VolumeSize=20,VolumeType=gp3,Encrypted=true,DeleteOnTermination=true}",
                 "--tag-specifications",tags "instance",tags "volume","--query","Instances[0].InstanceId"];
    _ = print "instance {iid}";
    iid.

elasticIp iid =
  found = K.awsMaybe ["ec2","describe-addresses","--filters","Name=tag:Name,Values={name Unit}","--query","Addresses[0].AllocationId"];
  alloc = if found != "" then found else K.aws ["ec2","allocate-address","--domain","vpc","--tag-specifications",tags "elastic-ip","--query","AllocationId"];
  _ = K.aws ["ec2","associate-address","--instance-id",iid,"--allocation-id",alloc,"--allow-reassociation"];
  alloc.

>! keyName = B.setting "KEY" "pos1-key";
   keyFile = B.setting "KEYFILE" "{B.setting "HOME" ""}/.ssh/{keyName}.pem";
   cidr = B.setting "SSH_CIDR" "{K.myAddress Unit}/32";
   _ = keyPair keyName keyFile;
   sg = securityGroup (defaultVpc Unit) cidr;
   iid = instance keyName sg;
   _ = K.aws ["ec2","wait","instance-running","--instance-ids",iid];
   alloc = elasticIp iid;
   ip = K.aws ["ec2","describe-addresses","--allocation-ids",alloc,"--query","Addresses[0].PublicIp"];
   old = if B.testPath "-f" K.stateFile then K.pairs (readPath K.stateFile) else [];
   st = [("INSTANCE_ID",iid),("SECURITY_GROUP",sg),("EIP_ALLOC",alloc),("PUBLIC_IP",ip),("SSH_KEY",keyFile),
         ("POS1_HOSTS",String.replace "." "-" ip + ".sslip.io"),("EXTRA_HOSTS",K.value "EXTRA_HOSTS" old)];
   _ = writePath K.stateFile (K.render st);
   print (K.render st).
