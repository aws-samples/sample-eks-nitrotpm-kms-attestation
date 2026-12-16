#!/usr/bin/env python3
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""lp/admin/policy-selftest.py - read-only self-test of the RENDERED ops policy, boundary policy AND the builder role inline policy (+ boundary) (iam:SimulateCustomPolicy,
no change in IAM). Run after `lp/admin/apply-policies.sh <role> --render-only` (inline mode or --managed):
    PREFIX=nitrotpmpoc ACCOUNT=<acct> REGION=<region> CLUSTER=<cluster> python3 lp/admin/policy-selftest.py
Each case states the expected decision (allowed / implicitDeny / explicitDeny) for one action + resource + context
(request tags, resource tags, boundary, PassedToService ...). Exit 1 if any case differs. Cases were written from the
statement table in lp/policy/README.md; add a case whenever a statement is added.
The builder subnet, the VPC and the EKS add-on registry account are read from the rendered policies.
Read cases (read-only tightening, v0.9; lp/policy/README.md): every read statement is tested with its realistic resource and
context (ReadRegional: aws:RequestedRegion; ReadKmsOwn: key ARN + aws:ResourceTag/Project; ReadKmsAlias: kms:RequestAlias;
ReadIamOwn: our role / profile / policy names; ReadOpsSelf: the ops role, its name read from the rendered policy (OPS_ROLE
overrides); ReadSecretsOwn: secret:<P>/*; ReadEcrOwn: repository/<P>-*) and negatively: foreign / untagged keys, foreign role /
profile / policy names, SimulatePrincipalPolicy on another principal, foreign secrets / repositories, another region / account,
the EC2 lp prefixes (nitrotpmec2, nitrotpmec2a).
Union (label union): every positive ops case evaluated against this ops policy TOGETHER with the rendered ops policies of the
EC2 lp (nitrotpmec2 and nitrotpmec2a) on the same role: an explicit Deny there must not take away anything the EKS lp needs.
("EC2 lp" = the lp layer of the companion sample sample-ec2-nitrotpm-kms-attestation.)
The EC2 policies are read from EC2_RENDERED (default ../sample-ec2-nitrotpm-kms-attestation/lp/policy/rendered; ':'-separated list of directories,
each with <prefix>-ops*.json); the union is part of `bad`; it is skipped (and said so) when no EC2 policy is found.
RENDERED=<dir> runs the cases on other rendered policies (e.g. a copy of the v0.8 ones: the new negative cases must fail there)."""
import json, sys, os
try:
    import boto3
    from botocore.config import Config
except ImportError:
    sys.exit('policy-selftest.py needs boto3 (pip3 install boto3) and AWS credentials; it calls iam:SimulateCustomPolicy')
P=os.environ.get('PREFIX','nitrotpmpoc'); A=os.environ['ACCOUNT']; R=os.environ['REGION']; CL=os.environ.get('CLUSTER','eks')
D=os.environ.get('RENDERED') or os.path.join(os.path.dirname(os.path.abspath(__file__)),'..','policy','rendered')
def load_ops(d, p):
    if not os.path.isdir(d): return []
    names=[f'{p}-ops.json']+sorted((f for f in os.listdir(d) if re.fullmatch(re.escape(p)+r'-ops-[0-9]+\.json',f)),key=lambda f:int(f.rsplit('-',1)[1].split('.')[0]))
    return [open(os.path.join(d,f)).read() for f in names if os.path.exists(os.path.join(d,f))]
import re
pols=load_ops(D,P)
bpol=open(os.path.join(D,f'{P}-boundary.json')).read()
import re
SUBNET=re.search(r'subnet/(subnet-[0-9a-f]+)',''.join(pols)).group(1); VPC=re.search(r'vpc/(vpc-[0-9a-f]+)',''.join(pols)).group(1)
CSG=re.search(r'security-group/(sg-[0-9a-f]+)',''.join(pols)).group(1)
BTYPES=[s for pp in pols for s in json.loads(pp)['Statement'] if s['Sid']=='Ec2RunInstance'][0]['Condition']['StringEquals']['ec2:InstanceType']
EKSACCT=re.search(r'ecr:[a-z0-9*-]+:(\d{12}):repository/\*',bpol).group(1)
def c(name, vals, typ='string'):
    return f'ContextKeyName={name},ContextKeyValues={vals},ContextKeyType={typ}'
IAM = boto3.client('iam', region_name=R, config=Config(retries={'max_attempts': 10, 'mode': 'standard'}, max_pool_connections=32))
def ctx_entry(e):   # 'ContextKeyName=n,ContextKeyValues=a,b,ContextKeyType=t' (the form c() writes) -> the API structure
    kv = dict(x.split('=', 1) for x in re.split(r',(?=ContextKey(?:Name|Values|Type)=)', e))
    return {'ContextKeyName': kv['ContextKeyName'], 'ContextKeyValues': kv['ContextKeyValues'].split(','), 'ContextKeyType': kv['ContextKeyType']}
RT=c('aws:RequestTag/Project',P); TK=c('aws:TagKeys','Project','stringList'); TK2=c('aws:TagKeys','Project,Name','stringList')
RES=c('aws:ResourceTag/Project',P); RG=c('aws:RequestedRegion',R)
B=f'arn:aws:iam::{A}:policy/{P}-boundary'
role=f'arn:aws:iam::{A}:role/{P}-p2-node-role'; brole=f'arn:aws:iam::{A}:role/{P}-p2-builder-role'; oth=f'arn:aws:iam::{A}:role/{P}-p2-other'
N=c('aws:PrincipalArn',role); BL=c('aws:PrincipalArn',brole)    # boundary cases: who is calling (node role / builder role)
IT=c('ec2:InstanceType',BTYPES[0]); IT2=c('ec2:InstanceType',BTYPES[1]); ITX=c('ec2:InstanceType','p5.48xlarge')
PB=c('iam:PermissionsBoundary',f'arn:aws:iam::{A}:policy/{P}-boundary'); PBX=c('iam:PermissionsBoundary',f'arn:aws:iam::{A}:policy/other-boundary')
IMDS=c('ec2:MetadataHttpTokens','required'); IMDS1=c('ec2:MetadataHttpTokens','optional')
KT='arn:aws:kms:%s:%s:key/' % (R,A)
RES_OTHER=c('aws:ResourceTag/Project','someone-else')
AE_OK=[c('eks:accessEntryType','EC2_LINUX'),c('eks:principalArn',f'arn:aws:iam::{A}:role/{P}-p2-node-role'),RT,TK]
CLU=f'arn:aws:eks:{R}:{A}:cluster/{CL}'
RG_OTHER=c('aws:RequestedRegion','us-east-1')
KEY=KT+'11111111-2222-3333-4444-555555555555'; KEY_NEW=KT+'bbbbbbbb-2222-3333-4444-555555555555'   # KEY_NEW: the key CreateKey --tags is creating
KEY_OR=f'arn:aws:kms:us-east-1:{A}:key/11111111-2222-3333-4444-555555555555'; KEY_OA=f'arn:aws:kms:{R}:111111111111:key/11111111-2222-3333-4444-555555555555'
_st={s.get('Sid'):s for pp in pols for s in json.loads(pp)['Statement']}
try: OPS=os.environ.get('OPS_ROLE') or _st['ReadOpsSelf']['Resource'][0].split(':role/',1)[1]   # apply-policies.sh <ops-role-name>
except (KeyError,IndexError,TypeError): OPS='ops-role'
OPS_ARN=f'arn:aws:iam::{A}:role/{OPS}'
try: CLROLE=_st['ReadEksRoles']['Resource'][0]   # the cluster's IAM role (apply-policies.sh reads it with eks:DescribeCluster)
except (KeyError,IndexError,TypeError): CLROLE=f'arn:aws:iam::{A}:role/cluster-role'
SLR_NG=f'arn:aws:iam::{A}:role/aws-service-role/eks-nodegroup.amazonaws.com/AWSServiceRoleForAmazonEKSNodegroup'
OTHERS=['nitrotpmec2','nitrotpmec2a']     # the EC2 lp prefixes that may share the ops role
def RESg(p): return c('aws:ResourceTag/Project',p)
def RA(al): return c('kms:RequestAlias',al)
def CA(a): return c('ec2:CreateAction',a)
def sec(n): return f'arn:aws:secretsmanager:{R}:{A}:secret:{n}-AbCdEf'
def ec2(r): return f'arn:aws:ec2:{R}:{A}:{r}'
def ec2g(r): return f'arn:aws:ec2:{R}::{r}'
def repo(n,reg=R,acct=A): return f'arn:aws:ecr:{reg}:{acct}:repository/{n}'
NGA=f'arn:aws:eks:{R}:{A}:nodegroup/{CL}/{P}-p2-prod/11111111-2222-3333-4444-555555555555'
AEA=f'arn:aws:eks:{R}:{A}:access-entry/{CL}/role/{A}/{P}-p2-node-role/11111111-2222-3333-4444-555555555555'
INST=ec2('instance/i-0123456789abcdef0')
tests=[
 # --- EC2 RunInstances: every resource type on its own
 ('allowed','ec2:RunInstances',f'arn:aws:ec2:{R}:{A}:instance/i-1',[RT,TK2,IMDS,IT]),                # build host type
 ('allowed','ec2:RunInstances',f'arn:aws:ec2:{R}:{A}:instance/i-1',[RT,TK2,IMDS,IT2]),               # node type (through the launch template of the node group)
 ('implicitDeny','ec2:RunInstances',f'arn:aws:ec2:{R}:{A}:instance/i-1',[RT,TK2,IMDS,ITX]),          # any other instance type
 ('implicitDeny','ec2:RunInstances',f'arn:aws:ec2:{R}:{A}:instance/i-1',[RT,TK2,IMDS]),              # no instance type in the request context
 ('implicitDeny','ec2:RunInstances',f'arn:aws:ec2:{R}:{A}:instance/i-1',[RT,TK2,IMDS1,IT]),   # IMDSv2 required
 ('implicitDeny','ec2:RunInstances',f'arn:aws:ec2:{R}:{A}:instance/i-1',[RT,TK2,IT]),         # no metadata option in the request
 ('implicitDeny','ec2:RunInstances',f'arn:aws:ec2:{R}:{A}:instance/i-1',[IMDS,IT]),           # untagged
 ('allowed','ec2:RunInstances',f'arn:aws:ec2:{R}:{A}:volume/vol-1',[RT,TK2]),
 ('allowed','ec2:RunInstances',f'arn:aws:ec2:{R}:{A}:network-interface/eni-1',[RT,TK2]),
 ('implicitDeny','ec2:RunInstances',f'arn:aws:ec2:{R}:{A}:volume/vol-1',[]),
 ('allowed','ec2:RunInstances',f'arn:aws:ec2:{R}::image/ami-1',[c('ec2:Owner','amazon')]),     # build host: official AL2023 (Ec2RunImage)
 ('allowed','ec2:RunInstances',f'arn:aws:ec2:{R}::image/ami-1',[c('ec2:Owner',A)]),            # node group launch template: our own AMI
 ('implicitDeny','ec2:RunInstances',f'arn:aws:ec2:{R}::image/ami-1',[c('ec2:Owner','111111111111')]),
 ('implicitDeny','ec2:RunInstances',f'arn:aws:ec2:{R}::image/ami-1',[c('ec2:Owner','aws-marketplace')]),
 ('implicitDeny','ec2:RunInstances',f'arn:aws:ec2:{R}::image/ami-1',[]),                        # no owner in the context
 ('allowed','ec2:RunInstances',f'arn:aws:ec2:{R}:{A}:subnet/{SUBNET}',[]),
 ('implicitDeny','ec2:RunInstances',f'arn:aws:ec2:{R}:{A}:subnet/subnet-0000000000000000f',[]),   # not the build host subnet
 ('allowed','ec2:RunInstances',f'arn:aws:ec2:{R}:{A}:security-group/sg-1',[RES]),
 ('implicitDeny','ec2:RunInstances',f'arn:aws:ec2:{R}:{A}:security-group/sg-1',[]),             # untagged / foreign SG
 ('implicitDeny','ec2:RunInstances',f'arn:aws:ec2:{R}:{A}:security-group/sg-1',[RT,TK2]),       # request tag does not tag an existing SG
 ('allowed','ec2:RunInstances',f'arn:aws:ec2:{R}:{A}:launch-template/lt-1',[RES]),                # our own tagged launch template (EKS CreateNodegroup checks the caller may use it)
 ('allowed','ec2:RunInstances',f'arn:aws:ec2:{R}:{A}:security-group/{CSG}',[c('ec2:LaunchTemplate',f'arn:aws:ec2:{R}:{A}:launch-template/lt-1')]),   # the cluster SG, only through a launch template
 ('implicitDeny','ec2:RunInstances',f'arn:aws:ec2:{R}:{A}:security-group/{CSG}',[]),                                  # ... not by a plain RunInstances
 ('implicitDeny','ec2:RunInstances',f'arn:aws:ec2:{R}:{A}:security-group/sg-0123456789abcdef0',[c('ec2:LaunchTemplate',f'arn:aws:ec2:{R}:{A}:launch-template/lt-1')]),  # any other untagged SG
 ('implicitDeny','ec2:RunInstances',f'arn:aws:ec2:{R}:{A}:launch-template/lt-1',[]),             # untagged / foreign launch template
 ('implicitDeny','ec2:RunInstances',f'arn:aws:ec2:{R}:{A}:launch-template/lt-1',[RT,TK2]),       # a request tag does not make a foreign template usable
 ('implicitDeny','ec2:RunInstances',f'arn:aws:ec2:{R}:{A}:launch-template/lt-1',[RES_OTHER]),
 ('implicitDeny','ec2:RunInstances',f'arn:aws:ec2:{R}::snapshot/snap-1',[RT,TK2,RES]),
 ('allowed','ec2:CreateSecurityGroup',f'arn:aws:ec2:{R}:{A}:vpc/{VPC}',[]),
 ('implicitDeny','ec2:CreateSecurityGroup',f'arn:aws:ec2:{R}:{A}:vpc/vpc-0000000000000000f',[]),   # not the cluster VPC
 ('allowed','ec2:CreateSecurityGroup',f'arn:aws:ec2:{R}:{A}:security-group/sg-1',[RT,TK2]),
 ('allowed','ec2:CreateLaunchTemplate',f'arn:aws:ec2:{R}:{A}:launch-template/lt-1',[RT,TK2]),
 ('implicitDeny','ec2:CreateLaunchTemplate',f'arn:aws:ec2:{R}:{A}:launch-template/lt-1',[]),
 ('allowed','ec2:CreateTags',f'arn:aws:ec2:{R}:{A}:instance/i-1',[RT,c('ec2:CreateAction','RunInstances')]),
 ('implicitDeny','ec2:CreateTags',f'arn:aws:ec2:{R}:{A}:instance/i-1',[RT]),
 ('allowed','ec2:CreateTags',f'arn:aws:ec2:{R}::image/ami-1',[RT,c('ec2:CreateAction','CopyImage')]),
 ('allowed','ec2:CopyImage',f'arn:aws:ec2:{R}::image/ami-1',[RT,TK2]),
 ('allowed','ec2:CopyImage',f'arn:aws:ec2:{R}::image/ami-1',[c('ec2:Owner','amazon'),c('ec2:Region',R)]),         # SOURCE image: Amazon-owned
 ('implicitDeny','ec2:CopyImage',f'arn:aws:ec2:{R}::image/ami-1',[c('ec2:Owner','111122223333'),c('ec2:Region',R)]),  # source image of another owner
 ('implicitDeny','ec2:CopyImage',f'arn:aws:ec2:{R}::image/ami-1',[c('ec2:Owner','amazon'),c('ec2:Region','us-east-1')]),  # source in another region
 ('allowed','ec2:CopyImage',f'arn:aws:ec2:{R}::snapshot/snap-1',[RT,TK]),                                               # snapshot created by copy-image (tag spec snapshot)
 ('implicitDeny','ec2:CopyImage',f'arn:aws:ec2:{R}::snapshot/snap-1',[]),                                               # ... only with the request tag
 ('implicitDeny','ec2:CopyImage',f'arn:aws:ec2:{R}::snapshot/snap-1',[RT,c('aws:TagKeys','Project,Owner','stringList')]),
 ('implicitDeny','ec2:CopyImage',f'arn:aws:ec2:{R}::image/ami-1',[]),                                                   # new image without request tag
 ('allowed','ec2:AttachVolume',f'arn:aws:ec2:{R}:{A}:volume/vol-1',[RES,RG]),
 ('allowed','ec2:AttachVolume',f'arn:aws:ec2:{R}:{A}:instance/i-1',[RES,RG]),
 ('implicitDeny','ec2:TerminateInstances',f'arn:aws:ec2:{R}:{A}:instance/i-1',[RG]),
 ('allowed','ec2:CreateVolume',f'arn:aws:ec2:{R}::snapshot/snap-1',[RES,RG]),                  # source snapshot must carry the tag (the copy-image snapshot does)
 ('implicitDeny','ec2:CreateVolume',f'arn:aws:ec2:{R}::snapshot/snap-1',[RG]),                 # untagged source snapshot
 ('implicitDeny','ec2:CreateVolume',f'arn:aws:ec2:{R}::snapshot/snap-1',[RT,TK2,RG]),          # a request tag does not make a foreign snapshot usable
 ('implicitDeny','ec2:CreateVolume',f'arn:aws:ec2:{R}::snapshot/snap-1',[RES_OTHER,RG]),
 ('allowed','ec2:CreateVolume',f'arn:aws:ec2:{R}:{A}:volume/vol-1',[RT,TK2]),                  # the new volume must be tagged on create
 ('implicitDeny','ec2:CreateVolume',f'arn:aws:ec2:{R}:{A}:volume/vol-1',[RES,RG]),             # ResourceTag does not authorise a new volume
 ('implicitDeny','ec2:CreateSnapshot','*',[RT,TK2,RES]),                                       # ops never snapshots (builder only)
 ('implicitDeny','ec2:RegisterImage','*',[RT,TK2,RES]),
 # --- IAM
 ('allowed','iam:CreateRole',role,[c('iam:PermissionsBoundary',B),RT,TK]),
 ('implicitDeny','iam:CreateRole',role,[RT,TK]),
 ('implicitDeny','iam:CreateRole',f'arn:aws:iam::{A}:role/other-x',[c('iam:PermissionsBoundary',B),RT,TK]),
 ('allowed','iam:CreateRole',brole,[c('iam:PermissionsBoundary',B),RT,TK]),
 ('implicitDeny','iam:CreateRole',oth,[c('iam:PermissionsBoundary',B),RT,TK]),                  # <P>-* but not one of the two pinned names
 ('implicitDeny','iam:CreateRole',role+'-2',[c('iam:PermissionsBoundary',B),RT,TK]),
 ('allowed','iam:TagRole',brole,[RT,TK]),
 ('implicitDeny','iam:TagRole',oth,[RT,TK]),
 ('allowed','iam:CreateInstanceProfile',f'arn:aws:iam::{A}:instance-profile/{P}-p2-builder-role',[RT,TK]),
 ('implicitDeny','iam:CreateInstanceProfile',f'arn:aws:iam::{A}:instance-profile/{P}-other',[RT,TK]),
 ('allowed','iam:AddRoleToInstanceProfile',f'arn:aws:iam::{A}:instance-profile/{P}-p2-builder-role',[RES]),
 ('implicitDeny','iam:AddRoleToInstanceProfile',f'arn:aws:iam::{A}:instance-profile/{P}-other',[RES]),
 ('implicitDeny','iam:PutRolePolicy',oth,[RES,PB]),
 ('allowed','iam:PutRolePolicy',brole,[RES,PB]),
 ('implicitDeny','iam:PutRolePolicy',brole,[RES]),                      # role without our boundary (or a different one)
 ('implicitDeny','iam:PutRolePolicy',brole,[RES,PBX]),
 ('implicitDeny','iam:DeleteRolePolicy',role,[RES,PBX]),
 ('allowed','iam:DeleteRolePolicy',role,[RES,PB]),
 ('allowed','iam:DetachRolePolicy',role,[RES,PB]),
 ('implicitDeny','iam:DetachRolePolicy',role,[RES]),
 ('allowed','iam:DeleteRole',role,[RES]),                               # DeleteRole / instance profile actions have no PermissionsBoundary key
 ('implicitDeny','iam:DeleteRole',oth,[RES]),
 ('allowed','iam:RemoveRoleFromInstanceProfile',f'arn:aws:iam::{A}:instance-profile/{P}-p2-builder-role',[RES]),
 ('allowed','iam:DeleteInstanceProfile',f'arn:aws:iam::{A}:instance-profile/{P}-p2-builder-role',[RES]),
 ('implicitDeny','iam:AttachRolePolicy',oth,[RES,PB,c('iam:PolicyARN','arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy')]),
 ('allowed','iam:PassRole',brole,[c('iam:PassedToService','ec2.amazonaws.com')]),
 ('implicitDeny','iam:PassRole',oth,[c('iam:PassedToService','ec2.amazonaws.com')]),
 ('implicitDeny','iam:PassRole',oth,[c('iam:PassedToService','eks.amazonaws.com')]),
 ('allowed','iam:TagRole',role,[RT,TK]),
 ('explicitDeny','iam:PutRolePermissionsBoundary',role,[]),
 ('explicitDeny','iam:DeleteRolePermissionsBoundary',role,[]),
 ('explicitDeny','iam:CreatePolicyVersion',B,[]),
 ('allowed','iam:AttachRolePolicy',role,[RES,PB,c('iam:PolicyARN','arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy')]),
 ('implicitDeny','iam:AttachRolePolicy',role,[RES,c('iam:PolicyARN','arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy')]),         # no boundary on the role
 ('implicitDeny','iam:AttachRolePolicy',role,[RES,PBX,c('iam:PolicyARN','arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy')]),
 ('implicitDeny','iam:AttachRolePolicy',role,[RES,PB,c('iam:PolicyARN','arn:aws:iam::aws:policy/AdministratorAccess')]),
 ('allowed','iam:PutRolePolicy',role,[RES,PB]),
 ('allowed','iam:PassRole',role,[c('iam:PassedToService','eks.amazonaws.com')]),
 ('implicitDeny','iam:PassRole',role,[c('iam:PassedToService','lambda.amazonaws.com')]),
 ('implicitDeny','iam:PassRole',f'arn:aws:iam::{A}:role/other',[c('iam:PassedToService','ec2.amazonaws.com')]),
 ('allowed','iam:CreateServiceLinkedRole',f'arn:aws:iam::{A}:role/aws-service-role/eks-nodegroup.amazonaws.com/AWSServiceRoleForAmazonEKSNodegroup',[c('iam:AWSServiceName','eks-nodegroup.amazonaws.com')]),
 # --- KMS
 ('allowed','kms:CreateKey','*',[RT,TK,RG]),
 ('implicitDeny','kms:CreateKey','*',[RG]),
 ('implicitDeny','kms:CreateKey','*',[RT,TK,c('aws:RequestedRegion','us-east-1')]),
 ('allowed','kms:TagResource',KEY_NEW,[RT,TK,RG,RES]),                          # CreateKey --tags: KMS evaluates the new key with the request tags (RequestTag and ResourceTag Project=P)
 ('implicitDeny','kms:TagResource',KT+'foreign',[RT,TK,RG]),                    # foreign key, no Project tag
 ('implicitDeny','kms:TagResource',KT+'foreign',[RT,TK,RG,RES_OTHER]),          # tagged for someone else
 ('implicitDeny','kms:TagResource','*',[TK,RG,RES_OTHER,c('aws:RequestTag/Project','other')]),  # another prefix's CreateKey: not ours, and NOT an explicit Deny (coexistence with the EC2 lp on the same ops role)
 ('implicitDeny','kms:UntagResource',KT+'foreign',[TK,RES_OTHER]),
 ('implicitDeny','kms:UntagResource',KT+'ours',[TK,RES]),                       # ops never untags (not even its own keys)
 ('allowed','kms:TagResource',KT+'ours',[RT,TK,RG,RES]),                        # own key: retag with Project=P is fine
 ('allowed','kms:CreateAlias',f'arn:aws:kms:{R}:{A}:alias/{P}-sign',[]),
 ('allowed','kms:CreateAlias',KT+'k1',[RES,RG]),
 ('implicitDeny','kms:CreateAlias',KT+'foreign',[RG]),                         # untagged key cannot be aliased
 ('implicitDeny','kms:CreateAlias',f'arn:aws:kms:{R}:{A}:alias/other',[]),
 ('allowed','kms:Sign',KT+'k1',[RES,RG]),
 ('implicitDeny','kms:Sign',KT+'foreign',[RG]),
 ('implicitDeny','kms:Decrypt',KT+'k1',[RES,RG]),
 ('implicitDeny','kms:PutKeyPolicy',KT+'foreign',[RG]),
 ('implicitDeny','kms:ScheduleKeyDeletion',KT+'foreign',[RG]),
 # --- secrets / ECR
 ('allowed','secretsmanager:CreateSecret',f'arn:aws:secretsmanager:{R}:{A}:secret:{P}/p2-x',[RT,TK]),
 ('implicitDeny','secretsmanager:GetSecretValue',f'arn:aws:secretsmanager:{R}:{A}:secret:{P}/p2-x',[RES]),
 ('allowed','ecr:CreateRepository',f'arn:aws:ecr:{R}:{A}:repository/{P}-demo',[RT,TK]),
 ('allowed','ecr:PutImage',f'arn:aws:ecr:{R}:{A}:repository/{P}-demo',[]),
 ('implicitDeny','ecr:PutImage',f'arn:aws:ecr:{R}:{A}:repository/other',[]),
 # --- EKS
 ('allowed','eks:CreateNodegroup',CLU,[RT,TK]),
 ('implicitDeny','eks:CreateNodegroup',f'arn:aws:eks:{R}:{A}:cluster/other',[RT,TK]),
 ('implicitDeny','eks:CreateNodegroup',CLU,[]),
 ('allowed','eks:CreateAccessEntry',CLU,AE_OK),
 ('implicitDeny','eks:CreateAccessEntry',CLU,[c('eks:accessEntryType','STANDARD')]+AE_OK[1:]),               # STANDARD entry = arbitrary access
 ('implicitDeny','eks:CreateAccessEntry',CLU,AE_OK+[c('eks:kubernetesGroups','system:masters','stringList')]),  # groups in the request
 ('implicitDeny','eks:CreateAccessEntry',CLU,AE_OK+[c('eks:username','admin')]),
 ('implicitDeny','eks:CreateAccessEntry',CLU,[AE_OK[0],c('eks:principalArn',f'arn:aws:iam::{A}:role/other-role'),RT,TK]),   # principal outside <P>-*
 ('implicitDeny','eks:CreateAccessEntry',CLU,[AE_OK[0],c('eks:principalArn',f'arn:aws:iam::{A}:role/{P}-p2-builder-role'),RT,TK]),   # <P>-* but not the node role
 ('implicitDeny','eks:CreateAccessEntry',CLU,[AE_OK[0],c('eks:principalArn',f'arn:aws:iam::{A}:role/{P}-p2-node-role-x'),RT,TK]),   # exact match, no wildcard
 ('implicitDeny','eks:CreateAccessEntry',CLU,[AE_OK[0],AE_OK[1],TK]),                                          # no request tag
 ('implicitDeny','eks:CreateAccessEntry',f'arn:aws:eks:{R}:{A}:cluster/other',AE_OK),
 ('allowed','eks:TagResource',f'arn:aws:eks:{R}:{A}:nodegroup/{CL}/{P}-p2-prod/uuid-1',[RT,TK]),
 ('allowed','eks:TagResource',f'arn:aws:eks:{R}:{A}:access-entry/{CL}/role/{A}/{P}-p2-node-role/uuid-1',[RT,TK]),
 ('implicitDeny','eks:TagResource',f'arn:aws:eks:{R}:{A}:nodegroup/{CL}/foreign-ng/uuid-1',[RT,TK]),         # foreign node group
 ('implicitDeny','eks:TagResource',f'arn:aws:eks:{R}:{A}:access-entry/{CL}/role/{A}/other-role/uuid-1',[RT,TK]),
 ('implicitDeny','eks:TagResource',f'arn:aws:eks:{R}:{A}:access-entry/{CL}/role/{A}/{P}-p2-builder-role/uuid-1',[RT,TK]),
 ('allowed','eks:TagResource',CLU,[RT,TK]),                                                                    # the cluster: authorisation of CreateNodegroup --tags
 ('implicitDeny','eks:TagResource',CLU,[]),                                                                    # ... only with the request tag
 ('implicitDeny','eks:TagResource',CLU,[RT,c('aws:TagKeys','Project,karpenter.sh/discovery','stringList')]),
 ('implicitDeny','eks:TagResource',f'arn:aws:eks:{R}:{A}:cluster/other-cluster',[RT,TK]),                     # other cluster
 ('implicitDeny','eks:TagResource',f'arn:aws:eks:{R}:{A}:nodegroup/other/{P}-x/uuid-1',[RT,TK]),             # other cluster
 ('allowed','eks:DeleteNodegroup',f'arn:aws:eks:{R}:{A}:nodegroup/{CL}/{P}-p2-prod/uuid',[RES,RG]),
 ('implicitDeny','eks:DeleteNodegroup',f'arn:aws:eks:{R}:{A}:nodegroup/{CL}/foreign-ng/uuid',[RG]),
 ('allowed','eks:DescribeCluster',CLU,[]),
 ('implicitDeny','eks:DescribeCluster',f'arn:aws:eks:{R}:{A}:cluster/other',[]),
 ('allowed','eks:DescribeUpdate',f'arn:aws:eks:{R}:{A}:nodegroup/{CL}/{P}-p2-prod/uuid',[]),
 ('allowed','eks:ListUpdates',CLU,[]),
 # --- SSM
 ('allowed','ssm:SendCommand',f'arn:aws:ec2:{R}:{A}:instance/i-1',[RES]),
 ('implicitDeny','ssm:SendCommand',f'arn:aws:ec2:{R}:{A}:instance/i-1',[]),
 ('allowed','ssm:SendCommand',f'arn:aws:ssm:{R}::document/AWS-RunShellScript',[]),
 ('implicitDeny','ssm:SendCommand',f'arn:aws:ssm:{R}::document/AWS-RunPowerShellScript',[]),
 ('allowed','ec2:GetConsoleOutput',f'arn:aws:ec2:{R}:{A}:instance/i-1',[RES,RG]),
 ('allowed','ssm:GetParameter',f'arn:aws:ssm:{R}::parameter/aws/service/eks/optimized-ami/1.34/amazon-linux-2023/x86_64/standard/recommended/image_id',[]),
 ('allowed','ec2:DescribeInstances','*',[RG]),
]
# --- v0.9 read-only tightening: read statements with realistic ARNs / context, and the negative classes
NROLE=role; BROLE=brole; BPROF=f'arn:aws:iam::{A}:instance-profile/{P}-p2-builder-role'
def pol_arn(n, acct=A): return f'arn:aws:iam::{acct}:policy/{n}'
READ_EC2=['ec2:DescribeImages','ec2:DescribeInstanceTypeOfferings','ec2:DescribeInstanceTypes','ec2:DescribeInstances','ec2:DescribeLaunchTemplateVersions',
          'ec2:DescribeLaunchTemplates','ec2:DescribeNetworkInterfaces','ec2:DescribeRouteTables','ec2:DescribeSecurityGroups','ec2:DescribeSnapshots',
          'ec2:DescribeSubnets','ec2:DescribeVolumes']
REGIONAL=READ_EC2+['kms:ListAliases','secretsmanager:ListSecrets','ecr:GetAuthorizationToken','ssm:DescribeInstanceInformation','ssm:GetCommandInvocation','tag:GetResources']
tests += [
 # ReadRegional: the listed actions, REGION only
 *[('allowed',a,'*',[RG]) for a in REGIONAL],
 *[('implicitDeny',a,'*',cx) for a in ['ec2:DescribeInstances','ec2:DescribeImages','tag:GetResources','ssm:GetCommandInvocation',
    'ssm:DescribeInstanceInformation','ecr:GetAuthorizationToken','kms:ListAliases','secretsmanager:ListSecrets'] for cx in [[RG_OTHER],[]]],
 *[('implicitDeny',a,'*',[RG]) for a in ['ec2:DescribeInstanceAttribute','ec2:DescribeKeyPairs','ec2:DescribeAddresses','ec2:DescribeVpcs',
    'ssm:DescribeParameters','ssm:ListCommands','secretsmanager:BatchGetSecretValue','kms:ListKeys','iam:ListRoles','iam:ListPolicies',
    'autoscaling:DescribeAutoScalingGroups','ecr:DescribeRegistry','eks:ListClusters']],
 # ReadKmsOwn: key/* of REGION + ACCOUNT, tagged Project=P
 *[('allowed',a,KEY,[RES]) for a in ['kms:DescribeKey','kms:GetKeyPolicy','kms:ListResourceTags']],
 *[('implicitDeny',a,KEY,cx) for a in ['kms:DescribeKey','kms:GetKeyPolicy','kms:ListResourceTags'] for cx in [[],[RES_OTHER],*[[RESg(x)] for x in OTHERS]]],
 *[('implicitDeny',a,k,[RES]) for a in ['kms:DescribeKey','kms:GetKeyPolicy','kms:ListResourceTags'] for k in [KEY_OR,KEY_OA]],
 # ReadKmsAlias: DescribeKey by our two alias names (probe before the key exists -> NotFoundException, not AccessDenied)
 *[('allowed','kms:DescribeKey',KEY,[RA(f'alias/{P}-{n}')]) for n in ['sign','p2-release']],
 *[('implicitDeny','kms:DescribeKey',KEY,[RA(al)]) for al in [f'alias/{P}-other',f'alias/{P}-release','alias/aws/ebs',*[f'alias/{x}-sign' for x in OTHERS],
    *[f'alias/{x}-b-release' for x in OTHERS]]],
 ('implicitDeny','kms:DescribeKey',KEY_OR,[RA(f'alias/{P}-sign')]),
 *[('implicitDeny',a,KEY,[RA(f'alias/{P}-sign')]) for a in ['kms:GetKeyPolicy','kms:ListResourceTags']],     # the alias grants DescribeKey only
 # KmsTagOnCreate on key/* of REGION + ACCOUNT
 ('implicitDeny','kms:TagResource',KEY_OR,[RT,TK,RG,RES]), ('implicitDeny','kms:TagResource',KEY_OR,[RT,TK,RG_OTHER,RES]),
 ('implicitDeny','kms:TagResource',KEY_OA,[RT,TK,RG,RES]), ('implicitDeny','kms:TagResource','*',[RT,TK,RG]),
 # ModifyDeleteTaggedKms: key/* of REGION + ACCOUNT
 *[('allowed',a,KEY,[RES,RG]) for a in ['kms:PutKeyPolicy','kms:ScheduleKeyDeletion','kms:Encrypt','kms:GetPublicKey','kms:DeleteAlias']],
 *[('implicitDeny',a,k,[RES,RG]) for a in ['kms:PutKeyPolicy','kms:ScheduleKeyDeletion','kms:Sign','kms:CreateAlias'] for k in [KEY_OR,KEY_OA]],
 ('implicitDeny','kms:PutKeyPolicy',f'arn:aws:kms:{R}:{A}:alias/{P}-sign',[RES,RG]),
 # ReadIamOwn: our fixed names only (no tag condition: a probe of a role that does not exist must be NoSuchEntity)
 *[('allowed',a,r,[]) for r in [NROLE,BROLE] for a in ['iam:GetRole','iam:GetRolePolicy','iam:ListRolePolicies','iam:ListAttachedRolePolicies',
    'iam:ListRoleTags','iam:ListInstanceProfilesForRole']],
 *[('allowed',a,BPROF,[]) for a in ['iam:GetInstanceProfile','iam:ListInstanceProfileTags']],
 *[('allowed','iam:GetPolicy',pol_arn(n),[]) for n in [f'{P}-boundary',f'{P}-ops',f'{P}-ops-2',f'{P}-ops-3']],    # preflight / env-check
 *[('implicitDeny',a,r,[]) for a in ['iam:GetRole','iam:ListRoleTags','iam:ListAttachedRolePolicies','iam:GetRolePolicy']
    for r in [f'arn:aws:iam::{A}:role/other',f'arn:aws:iam::{A}:role/{P}-x',oth,role+'-2',f'arn:aws:iam::111111111111:role/{P}-p2-node-role',
              f'arn:aws:iam::{A}:role/x{OPS}',f'arn:aws:iam::{A}:role/{OPS}x',f'arn:aws:iam::111111111111:role/{OPS}']],
 *[('implicitDeny',a,f'arn:aws:iam::{A}:instance-profile/{n}',[]) for a in ['iam:GetInstanceProfile','iam:ListInstanceProfileTags'] for n in ['other',f'{P}-other',f'{P}-p2-node-role']],
 *[('implicitDeny',a,p_,[]) for a in ['iam:GetPolicy','iam:GetPolicyVersion'] for p_ in [pol_arn('other'),pol_arn(f'{P}-x'),pol_arn(f'{P}-ops-10'),
    'arn:aws:iam::aws:policy/AdministratorAccess',pol_arn(f'{P}-boundary','111111111111')]],
 ('implicitDeny','iam:GetPolicyVersion',pol_arn(f'{P}-boundary'),[]),                                # not used by ops
 # ReadEksRoles: eks:CreateNodegroup reads the cluster role (and the node group service-linked role) with the CALLER's credentials
 *[('allowed',a,r,[]) for a in ['iam:GetRole','iam:ListAttachedRolePolicies'] for r in [CLROLE,SLR_NG]],
 *[('implicitDeny',a,r,[]) for a in ['iam:GetRolePolicy','iam:ListRolePolicies','iam:ListRoleTags','iam:PassRole','iam:UpdateAssumeRolePolicy'] for r in [CLROLE,SLR_NG]],
 ('implicitDeny','iam:GetRole',f'arn:aws:iam::{A}:role/aws-service-role/eks.amazonaws.com/AWSServiceRoleForAmazonEKS',[]),
 ('implicitDeny','iam:GetRole',CLROLE+'x',[]),
 # ReadOpsSelf: the ops role reads / simulates only itself
 *[('allowed',a,OPS_ARN,[]) for a in ['iam:SimulatePrincipalPolicy','iam:GetRole','iam:ListAttachedRolePolicies','iam:ListRolePolicies']],
 ('allowed','iam:GetRole',f'arn:aws:iam::{A}:role/some/path/{OPS}',[]),
 *[('implicitDeny','iam:SimulatePrincipalPolicy',r,[]) for r in [f'arn:aws:iam::{A}:role/other',NROLE,BROLE,f'arn:aws:iam::{A}:user/admin',
    f'arn:aws:iam::111111111111:role/{OPS}',f'arn:aws:iam::{A}:role/{OPS}x']],
 *[('implicitDeny',a,OPS_ARN,[]) for a in ['iam:ListRoleTags','iam:GetRolePolicy','iam:UpdateAssumeRolePolicy']],
 # ReadSecretsOwn: <P>/* only
 ('allowed','secretsmanager:DescribeSecret',sec(f'{P}/p2-wallet'),[]),
 ('allowed','secretsmanager:DescribeSecret',sec(f'{P}/p2-web'),[RES_OTHER]),           # foreign tag still readable by name (seal refuses it by tag)
 *[('implicitDeny','secretsmanager:DescribeSecret',r,[]) for r in [sec('other/x'),sec(f'{P}x/p2-wallet'),
    f'arn:aws:secretsmanager:us-east-1:{A}:secret:{P}/p2-wallet-AbCdEf',f'arn:aws:secretsmanager:{R}:111111111111:secret:{P}/p2-wallet-AbCdEf']],
 # ModifyDeleteTaggedSecrets: <P>/* only
 *[('allowed',a,sec(f'{P}/p2-wallet'),[RES,RG]) for a in ['secretsmanager:PutSecretValue','secretsmanager:DeleteSecret']],
 *[('implicitDeny',a,sec(f'{P}/p2-wallet'),[RG]) for a in ['secretsmanager:PutSecretValue','secretsmanager:DeleteSecret']],
 *[('implicitDeny',a,sec('other/x'),[RES,RG]) for a in ['secretsmanager:PutSecretValue','secretsmanager:DeleteSecret']],
 # ReadEcrOwn + ModifyDeleteTaggedEcr: repository/<P>-* of REGION + ACCOUNT
 *[('allowed',a,repo(f'{P}-demo'),[]) for a in ['ecr:DescribeRepositories','ecr:DescribeImages','ecr:ListTagsForResource']],
 *[('implicitDeny',a,r,[]) for a in ['ecr:DescribeRepositories','ecr:DescribeImages','ecr:ListTagsForResource']
    for r in [repo('other'),repo(f'{P}-demo','us-east-1'),repo(f'{P}-demo',acct='111111111111'),repo('nitrotpmec2-demo')]],
 *[('allowed',a,repo(f'{P}-demo'),[RES,RG]) for a in ['ecr:PutImageTagMutability','ecr:DeleteRepository','ecr:BatchDeleteImage']],
 *[('implicitDeny',a,r,cx) for a in ['ecr:PutImageTagMutability','ecr:DeleteRepository','ecr:BatchDeleteImage']
    for r,cx in [(repo(f'{P}-demo'),[RG]),(repo('other'),[RES,RG]),(repo(f'{P}-demo','us-east-1'),[RES,RG])]],
 # ModifyDeleteTaggedEks: node groups <P>-* and the access entry of <P>-p2-node-role in CLUSTER only
 *[('allowed',a,NGA,[RES,RG]) for a in ['eks:UpdateNodegroupVersion','eks:UpdateNodegroupConfig','eks:DeleteNodegroup']],
 ('allowed','eks:DeleteAccessEntry',AEA,[RES,RG]),
 *[('implicitDeny',a,r,[RES,RG]) for a in ['eks:UpdateNodegroupVersion','eks:UpdateNodegroupConfig','eks:DeleteNodegroup']
    for r in [f'arn:aws:eks:{R}:{A}:nodegroup/{CL}/eksNodegroup-x/uuid',f'arn:aws:eks:{R}:{A}:nodegroup/other/{P}-p2-prod/uuid',
              f'arn:aws:eks:us-east-1:{A}:nodegroup/{CL}/{P}-p2-prod/uuid',CLU]],
 *[('implicitDeny','eks:DeleteAccessEntry',r,[RES,RG]) for r in [f'arn:aws:eks:{R}:{A}:access-entry/{CL}/role/{A}/other-role/uuid',
    f'arn:aws:eks:{R}:{A}:access-entry/{CL}/role/{A}/{P}-p2-builder-role/uuid',f'arn:aws:eks:{R}:{A}:access-entry/other/role/{A}/{P}-p2-node-role/uuid']],
 ('implicitDeny','eks:DeleteAccessEntry',AEA,[RG]),
 # ModifyDeleteTaggedEc2: ARNs of REGION + ACCOUNT
 *[('allowed',a,r,[RES,RG]) for a,r in [('ec2:StartInstances',INST),('ec2:StopInstances',INST),('ec2:GetConsoleOutput',INST),
    ('ec2:DetachVolume',ec2('volume/vol-1')),('ec2:DeleteVolume',ec2('volume/vol-1')),('ec2:DeregisterImage',ec2g('image/ami-1')),
    ('ec2:DeleteSnapshot',ec2g('snapshot/snap-1')),('ec2:CreateLaunchTemplateVersion',ec2('launch-template/lt-1')),
    ('ec2:DeleteLaunchTemplate',ec2('launch-template/lt-1')),('ec2:DeleteSecurityGroup',ec2('security-group/sg-1'))]],
 *[('implicitDeny',a,r,[RES,RG]) for a,r in [('ec2:TerminateInstances',f'arn:aws:ec2:{R}:111111111111:instance/i-0123456789abcdef0'),
    ('ec2:TerminateInstances',f'arn:aws:ec2:us-east-1:{A}:instance/i-0123456789abcdef0'),('ec2:DeregisterImage','arn:aws:ec2:us-east-1::image/ami-1'),
    ('ec2:DeleteSnapshot','arn:aws:ec2:us-east-1::snapshot/snap-1'),('ec2:DeleteVolume',f'arn:aws:ec2:us-east-1:{A}:volume/vol-1'),
    ('ec2:StopInstances',ec2('elastic-ip/eipalloc-1')),('ec2:DeleteSecurityGroup',ec2('vpc/vpc-1'))]],
 # Ec2TagOnCreate: the 7 types ops creates, REGION only
 *[('allowed','ec2:CreateTags',r,[RT,CA(a)]) for r,a in [(INST,'RunInstances'),(ec2('volume/vol-1'),'CreateVolume'),(ec2('network-interface/eni-1'),'RunInstances'),
    (ec2('launch-template/lt-1'),'CreateLaunchTemplate'),(ec2('security-group/sg-1'),'CreateSecurityGroup'),(ec2g('image/ami-1'),'CopyImage'),(ec2g('snapshot/snap-1'),'CopyImage')]],
 *[('implicitDeny','ec2:CreateTags',r,[RT,CA('RunInstances')]) for r in [ec2('key-pair/k'),ec2('elastic-ip/eipalloc-1'),ec2('vpc/vpc-1'),
    f'arn:aws:ec2:us-east-1:{A}:instance/i-0123456789abcdef0','arn:aws:ec2:us-east-1::image/ami-1']],
 ('implicitDeny','ec2:CreateTags',ec2('subnet/subnet-1'),[RT,CA('CreateSecurityGroup')]),
]
# the EC2 lp prefixes: nothing of theirs is readable / writable by name or tag
for x in OTHERS:
    tests += [('implicitDeny',a,role_x,[]) for a in ['iam:GetRole','iam:ListRoleTags','iam:GetRolePolicy','iam:ListAttachedRolePolicies']
              for role_x in [f'arn:aws:iam::{A}:role/{x}-builder-role',f'arn:aws:iam::{A}:role/{x}-b-role',f'arn:aws:iam::{A}:role/{x}-p2-node-role']]
    tests += [('implicitDeny',a,f'arn:aws:iam::{A}:instance-profile/{x}-b-role',[]) for a in ['iam:GetInstanceProfile','iam:ListInstanceProfileTags']]
    tests += [('implicitDeny','iam:GetPolicy',pol_arn(f'{x}-boundary'),[]),('implicitDeny','iam:GetPolicy',pol_arn(f'{x}-ops'),[])]
    tests += [('implicitDeny','secretsmanager:DescribeSecret',sec(f'{x}/b-wallet'),[])]
    tests += [('implicitDeny',a,r,[RESg(x),RG]) for a,r in [('ec2:TerminateInstances',INST),('ec2:StopInstances',INST),('ec2:DeleteVolume',ec2('volume/vol-1')),
              ('ec2:DeregisterImage',ec2g('image/ami-1')),('ec2:DeleteLaunchTemplate',ec2('launch-template/lt-1')),('kms:PutKeyPolicy',KEY),
              ('kms:ScheduleKeyDeletion',KEY),('kms:Sign',KEY),('kms:Encrypt',KEY),('secretsmanager:PutSecretValue',sec(f'{x}/b-wallet')),
              ('secretsmanager:DeleteSecret',sec(f'{x}/b-wallet'))]]
    tests += [('implicitDeny','iam:CreateRole',f'arn:aws:iam::{A}:role/{x}-b-role',[c('iam:PermissionsBoundary',f'arn:aws:iam::{A}:policy/{x}-boundary'),c('aws:RequestTag/Project',x),TK]),
              ('implicitDeny','iam:PassRole',f'arn:aws:iam::{A}:role/{x}-b-role',[c('iam:PassedToService','ec2.amazonaws.com')]),
              ('implicitDeny','kms:CreateKey','*',[c('aws:RequestTag/Project',x),TK,RG]),
              ('implicitDeny','kms:TagResource',KEY,[c('aws:RequestTag/Project',x),TK,RG,RESg(x)]),
              ('implicitDeny','kms:CreateAlias',f'arn:aws:kms:{R}:{A}:alias/{x}-sign',[]),
              ('implicitDeny','secretsmanager:CreateSecret',sec(f'{x}/b-wallet'),[RT,TK])]
# --- boundary policy (upper limit of every role ops creates): cases are evaluated against the boundary alone
ALIAS=c('kms:ResourceAliases',f'alias/{P}-p2-release','stringList'); ALIAS_OTHER=c('kms:ResourceAliases','alias/other','stringList')
btests=[
 ('allowed','ssm:UpdateInstanceInformation','*',[BL,RG]),
 ('implicitDeny','ssm:GetParameter','*',[BL]),                       # not needed by the SSM agent for Run Command
 ('implicitDeny','ssm:GetParameters','*',[BL]),
 ('implicitDeny','eks-auth:AssumeRoleForPodIdentity',CLU,[N]),      # Pod Identity is not used
 ('allowed','eks:DescribeCluster',CLU,[N]),
 ('implicitDeny','eks:DescribeCluster',f'arn:aws:eks:{R}:{A}:cluster/other',[N]),
 ('allowed','ec2:DescribeInstances','*',[N,RG]),
 ('allowed','ec2:CreateNetworkInterface','*',[N,RG]),               # VPC CNI (AmazonEKS_CNI_Policy)
 ('allowed','ecr:GetAuthorizationToken','*',[N]),
 ('allowed','ecr:BatchGetImage',f'arn:aws:ecr:{R}:{A}:repository/{P}-demo',[N]),
 ('allowed','ecr:BatchGetImage',f'arn:aws:ecr:{R}:{A}:repository/{P}-demo',[BL]),             # builder checks layers too
 ('allowed','ecr:GetDownloadUrlForLayer',f'arn:aws:ecr:{R}:{A}:repository/{P}-demo',[BL]),     # ... and reads the vendor-crictl artifact (step build)
 ('allowed','ecr:GetAuthorizationToken','*',[BL]),
 ('allowed','ec2:DescribeInstances','*',[BL,RG]),
 # --- who may use what: node-only actions from the builder role, builder-only actions from the node role, and a third principal
 ('implicitDeny','ec2:CreateNetworkInterface','*',[BL,RG]),
 ('implicitDeny','eks:DescribeCluster',CLU,[BL]),
 ('implicitDeny','secretsmanager:GetSecretValue',f'arn:aws:secretsmanager:{R}:{A}:secret:{P}/p2-wallet',[BL]),
 ('implicitDeny','kms:Decrypt',KT+'k1',[RES,ALIAS,BL]),
 ('implicitDeny','ecr:BatchGetImage',f'arn:aws:ecr:us-west-2:{EKSACCT}:repository/amazon-k8s-cni-init',[BL]),
 ('allowed','ssm:UpdateInstanceInformation','*',[N,RG]),                       # node role may register with SSM (only used when lp.env ENABLE_SSM=true)
 ('implicitDeny','ec2:CreateSnapshot',f'arn:aws:ec2:{R}:{A}:volume/vol-1',[RES,N]),
 ('implicitDeny','ec2:CreateVolume',f'arn:aws:ec2:{R}:{A}:volume/vol-1',[RT,TK2,N]),
 ('implicitDeny','ec2:RegisterImage',f'arn:aws:ec2:{R}::image/ami-1',[RT,TK2,N]),
 ('implicitDeny','ec2:AttachVolume',f'arn:aws:ec2:{R}:{A}:volume/vol-1',[RES,N]),
 ('implicitDeny','ecr:PutImage',f'arn:aws:ecr:{R}:{A}:repository/{P}-demo',[N]),
 ('implicitDeny','ec2:CreateNetworkInterface','*',[c('aws:PrincipalArn',f'arn:aws:iam::{A}:role/{P}-p2-other'),RG]),   # another role (even <P>-*)
 ('implicitDeny','kms:Decrypt',KT+'k1',[RES,ALIAS,c('aws:PrincipalArn',f'arn:aws:iam::{A}:role/other')]),
 ('implicitDeny','ssm:UpdateInstanceInformation','*',[RG]),                 # no principal context at all
 ('implicitDeny','ecr:BatchGetImage',f'arn:aws:ecr:{R}:{A}:repository/other-repo',[N]),     # own repos outside <P>-*
 ('allowed','ecr:BatchGetImage',f'arn:aws:ecr:{R}:{EKSACCT}:repository/amazon-k8s-cni',[N]),   # EKS add-on images
 ('allowed','ecr:BatchGetImage',f'arn:aws:ecr:us-west-2:{EKSACCT}:repository/amazon-k8s-cni-init',[N]),   # the cluster's CNI images come from us-west-2
 ('allowed','ecr:GetDownloadUrlForLayer',f'arn:aws:ecr:us-west-2:{EKSACCT}:repository/amazon/aws-network-policy-agent',[N]),
 ('implicitDeny','ecr:PutImage',f'arn:aws:ecr:us-west-2:{EKSACCT}:repository/amazon-k8s-cni-init',[N]),
 ('implicitDeny','ecr:BatchGetImage',f'arn:aws:ecr:us-west-2:{A}:repository/{P}-demo',[N]),                       # own account in another region is NOT covered by the wildcard
 ('implicitDeny','ecr:BatchGetImage',f'arn:aws:ecr:{R}:111111111111:repository/foreign',[N]),
 ('implicitDeny','ecr:PutImage',f'arn:aws:ecr:{R}:{EKSACCT}:repository/amazon-k8s-cni',[N]),
 ('allowed','ecr:PutImage',f'arn:aws:ecr:{R}:{A}:repository/{P}-demo',[BL]),
 ('implicitDeny','ecr:PutImage',f'arn:aws:ecr:{R}:{A}:repository/{P}-other',[BL]),
 ('allowed','secretsmanager:GetSecretValue',f'arn:aws:secretsmanager:{R}:{A}:secret:{P}/p2-wallet',[N]),
 ('implicitDeny','secretsmanager:GetSecretValue',f'arn:aws:secretsmanager:{R}:{A}:secret:other/x',[N]),
 ('allowed','kms:Decrypt',KT+'k1',[RES,ALIAS,N]),
 ('implicitDeny','kms:Decrypt',KT+'k1',[RES,N]),                      # tagged key without a <P>-* alias
 ('implicitDeny','kms:Decrypt',KT+'k1',[RES,ALIAS_OTHER,N]),
 ('implicitDeny','kms:Decrypt',KT+'k1',[ALIAS,N]),                    # alias without the tag
 ('implicitDeny','kms:Sign',KT+'k1',[RES,ALIAS,N]),
 # builder: source and new resource of one call are checked separately
 ('allowed','ec2:CreateSnapshot',f'arn:aws:ec2:{R}:{A}:volume/vol-1',[RES,BL]),                     # source volume tagged
 ('implicitDeny','ec2:CreateSnapshot',f'arn:aws:ec2:{R}:{A}:volume/vol-1',[BL]),                  # CreateSnapshot of an untagged volume
 ('implicitDeny','ec2:CreateSnapshot',f'arn:aws:ec2:{R}:{A}:volume/vol-1',[RT,TK2,BL]),            # request tag does not authorise the source volume
 ('implicitDeny','ec2:CreateSnapshot',f'arn:aws:ec2:{R}:{A}:volume/vol-1',[RES_OTHER,BL]),
 ('allowed','ec2:CreateSnapshot',f'arn:aws:ec2:{R}::snapshot/snap-1',[RT,TK2,BL]),                  # new snapshot tagged on create
 ('implicitDeny','ec2:CreateSnapshot',f'arn:aws:ec2:{R}::snapshot/snap-1',[BL]),
 ('implicitDeny','ec2:CreateSnapshot',f'arn:aws:ec2:{R}::snapshot/snap-1',[RES,BL]),
 ('implicitDeny','ec2:CreateSnapshot',f'arn:aws:ec2:{R}::snapshot/snap-1',[RT,c('aws:TagKeys','Project,Owner','stringList'),BL]),
 ('allowed','ec2:CreateVolume',f'arn:aws:ec2:{R}::snapshot/snap-1',[RES,BL]),                       # source snapshot tagged
 ('implicitDeny','ec2:CreateVolume',f'arn:aws:ec2:{R}::snapshot/snap-1',[BL]),                    # CreateVolume from an untagged snapshot
 ('implicitDeny','ec2:CreateVolume',f'arn:aws:ec2:{R}::snapshot/snap-1',[RT,TK2,BL]),
 ('allowed','ec2:CreateVolume',f'arn:aws:ec2:{R}:{A}:volume/vol-1',[RT,TK2,BL]),                    # new volume tagged on create
 ('implicitDeny','ec2:CreateVolume',f'arn:aws:ec2:{R}:{A}:volume/vol-1',[BL]),
 ('implicitDeny','ec2:CreateVolume',f'arn:aws:ec2:{R}:{A}:volume/vol-1',[RES,BL]),
 ('allowed','ec2:RegisterImage',f'arn:aws:ec2:{R}::image/ami-1',[RT,TK2,BL]),
 ('implicitDeny','ec2:RegisterImage',f'arn:aws:ec2:{R}::image/ami-1',[BL]),
 ('allowed','ec2:RegisterImage',f'arn:aws:ec2:{R}::snapshot/snap-1',[RES,BL]),                      # referenced snapshot must be tagged
 ('implicitDeny','ec2:RegisterImage',f'arn:aws:ec2:{R}::snapshot/snap-1',[BL]),
 ('implicitDeny','ec2:RegisterImage',f'arn:aws:ec2:{R}::snapshot/snap-1',[RT,TK2,BL]),
 ('allowed','ec2:AttachVolume',f'arn:aws:ec2:{R}:{A}:volume/vol-1',[RES,BL]),
 ('implicitDeny','ec2:AttachVolume',f'arn:aws:ec2:{R}:{A}:volume/vol-1',[BL]),
 ('allowed','ec2:DeleteVolume',f'arn:aws:ec2:{R}:{A}:volume/vol-1',[RES,BL]),
 ('implicitDeny','ec2:DeleteVolume',f'arn:aws:ec2:{R}:{A}:volume/vol-1',[BL]),
 ('allowed','ec2:CreateTags',f'arn:aws:ec2:{R}:{A}:network-interface/eni-1',[c('ec2:CreateAction','CreateNetworkInterface'),N]),
 ('implicitDeny','ec2:CreateTags',f'arn:aws:ec2:{R}:{A}:instance/i-1',[c('ec2:CreateAction','RunInstances'),RT,BL]),
 ('allowed','ec2:CreateTags',f'arn:aws:ec2:{R}:{A}:network-interface/eni-1',[RES,c('aws:TagKeys','cluster.k8s.amazonaws.com/name,eks:eni:owner,node.k8s.amazonaws.com/instance_id','stringList'),N]),                      # CNI tags the node's own (Project-tagged) primary ENI
 ('implicitDeny','ec2:CreateTags',f'arn:aws:ec2:{R}:{A}:network-interface/eni-1',[c('aws:TagKeys','cluster.k8s.amazonaws.com/name,eks:eni:owner,node.k8s.amazonaws.com/instance_id','stringList'),N]),                  # untagged / foreign ENI
 ('implicitDeny','ec2:CreateTags',f'arn:aws:ec2:{R}:{A}:network-interface/eni-1',[RES_OTHER,c('aws:TagKeys','cluster.k8s.amazonaws.com/name,eks:eni:owner,node.k8s.amazonaws.com/instance_id','stringList'),N]),
 ('implicitDeny','ec2:CreateTags',f'arn:aws:ec2:{R}:{A}:network-interface/eni-1',[RES,c('aws:TagKeys','Project','stringList'),N]),   # only the CNI's three tag keys
 ('implicitDeny','ec2:CreateTags',f'arn:aws:ec2:{R}:{A}:network-interface/eni-1',[RES,c('aws:TagKeys','cluster.k8s.amazonaws.com/name,Project','stringList'),N]),
 ('implicitDeny','iam:CreateRole',role,[N]),
 ('implicitDeny','s3:GetObject','arn:aws:s3:::any/object',[N]),
 ('implicitDeny','sts:AssumeRole',role,[N]),
 # v0.9: region / principal on the statements that were Resource "*" without a condition
 ('implicitDeny','ssm:UpdateInstanceInformation','*',[BL,RG_OTHER]),      # SsmManagedInstance: REGION only
 ('implicitDeny','ssm:UpdateInstanceInformation','*',[BL]),
 ('implicitDeny','ssmmessages:OpenDataChannel','*',[N,RG_OTHER]),
 ('allowed','ec2:DescribeNetworkInterfaces','*',[N,RG]),                  # NodeAndBuilderDescribe: both roles, REGION only
 ('allowed','ec2:DescribeSnapshots','*',[BL,RG]),
 ('implicitDeny','ec2:DescribeInstances','*',[N,RG_OTHER]),
 ('implicitDeny','ec2:DescribeInstances','*',[N]),
 ('implicitDeny','ec2:DescribeInstances','*',[RG]),                       # no principal (the boundary on a role that is not ours)
 ('implicitDeny','ec2:DescribeInstances','*',[c('aws:PrincipalArn',f'arn:aws:iam::{A}:role/{P}-p2-other'),RG]),
 ('implicitDeny','ec2:DescribeInstances','*',[c('aws:PrincipalArn',f'arn:aws:iam::{A}:role/other-role'),RG]),
 ('implicitDeny','ec2:DescribeInstances','*',[c('aws:PrincipalArn',f'arn:aws:iam::111111111111:role/{P}-p2-node-role'),RG]),
 ('implicitDeny','ec2:CreateNetworkInterface','*',[N,RG_OTHER]),          # NodeEniOps: REGION only
 ('implicitDeny','ec2:DeleteNetworkInterface','*',[N]),
 ('allowed','ecr:GetAuthorizationToken','*',[N,c('aws:RequestedRegion','us-west-2')]),   # EcrAuthToken: no region (kubelet asks the add-on registry region, us-west-2 here, for the token)
 ('allowed','ecr:GetAuthorizationToken','*',[BL,RG]),
 ('implicitDeny','ecr:GetAuthorizationToken','*',[RG]),                   # EcrAuthToken: our two roles only
 ('implicitDeny','ecr:GetAuthorizationToken','*',[c('aws:PrincipalArn',f'arn:aws:iam::{A}:role/other-role'),RG]),
 ('allowed','eks:DescribeCluster',CLU,[N]),                               # NodeReads (merged: EksDescribeCluster + EcrPullEksAddonImages + ReadPrefixSecrets)
 ('implicitDeny','secretsmanager:GetSecretValue',CLU,[N]),               # merged statement: actions only on their own resource type
 ('implicitDeny','eks:DescribeCluster',f'arn:aws:secretsmanager:{R}:{A}:secret:{P}/p2-wallet',[N]),
 ('implicitDeny','ecr:BatchGetImage',f'arn:aws:secretsmanager:{R}:{A}:secret:{P}/p2-wallet',[N]),
 *[('implicitDeny','secretsmanager:GetSecretValue',sec(f'{x}/b-wallet'),[N]) for x in OTHERS],
 ('implicitDeny','ec2:DescribeVolumes','*',[c('aws:PrincipalArn',f'arn:aws:iam::{A}:role/nitrotpmec2-builder-role'),RG]),
]
# --- builder role: its inline policy (the heredoc in phase2/build/10-builder.sh), evaluated together with the boundary
import re as _re
_bsrc=open(os.path.join(os.path.dirname(os.path.abspath(__file__)),'..','..','phase2','build','10-builder.sh')).read()
bldpol=_re.search(r"<<'JSON'\n(.*?)\nJSON\n",_bsrc,_re.S).group(1)
bldpol=bldpol.replace('__P__',P).replace('__R__',R).replace('__A__',A).replace('__S__','snap-0123456789abcdef0'); json.loads(bldpol)
DEMO=f'arn:aws:ecr:{R}:{A}:repository/{P}-demo'
bldtests=[
 ('allowed','ecr:BatchGetImage',DEMO,[BL]),                                   # step build: read the vendor-crictl-<ver> artifact back
 ('allowed','ecr:GetDownloadUrlForLayer',DEMO,[BL]),
 ('implicitDeny','ecr:BatchGetImage',f'arn:aws:ecr:{R}:{A}:repository/{P}-other',[BL]),     # another <P>-* repo: boundary would allow it, the inline policy does not
 ('implicitDeny','ecr:GetDownloadUrlForLayer',f'arn:aws:ecr:{R}:{A}:repository/{P}-other',[BL]),
 ('implicitDeny','ecr:BatchGetImage',f'arn:aws:ecr:{R}:{A}:repository/other',[BL]),
 ('implicitDeny','ecr:BatchGetImage',f'arn:aws:ecr:us-west-2:{A}:repository/{P}-demo',[BL]),  # same name, other region
 ('implicitDeny','ecr:BatchGetImage',f'arn:aws:ecr:{R}:111111111111:repository/{P}-demo',[BL]),
 ('allowed','ecr:PutImage',DEMO,[BL]),
 ('allowed','ecr:BatchCheckLayerAvailability',DEMO,[BL]),
 ('implicitDeny','ecr:PutImage',f'arn:aws:ecr:{R}:{A}:repository/{P}-other',[BL]),
 ('implicitDeny','ecr:DeleteRepository',DEMO,[BL]),
 ('implicitDeny','ecr:BatchDeleteImage',DEMO,[BL]),
 # v0.9: no Resource "*" without a condition in the inline policy
 ('allowed','ec2:DescribeSnapshots','*',[BL,RG]), ('allowed','ec2:DescribeVolumes','*',[BL,RG]), ('allowed','ec2:DescribeImages','*',[BL,RG]),
 ('implicitDeny','ec2:DescribeSnapshots','*',[BL,RG_OTHER]),
 ('implicitDeny','ec2:DescribeImages','*',[BL]),
 ('allowed','ec2:RegisterImage',ec2g('image/ami-1'),[RT,TK2,BL]),
 ('allowed','ec2:RegisterImage',ec2g('snapshot/snap-1'),[RES,BL]),
 ('implicitDeny','ec2:RegisterImage','arn:aws:ec2:us-east-1::image/ami-1',[RT,TK2,BL]),
 ('implicitDeny','ec2:RegisterImage',ec2g('snapshot/snap-1'),[BL]),
 ('allowed','ec2:CreateTags',ec2('volume/vol-1'),[RT,CA('CreateVolume'),BL]),
 ('allowed','ec2:CreateTags',ec2g('snapshot/snap-1'),[RT,CA('CreateSnapshot'),BL]),
 ('allowed','ec2:CreateTags',ec2g('image/ami-1'),[RT,CA('RegisterImage'),BL]),
 ('implicitDeny','ec2:CreateTags',INST,[RT,CA('RunInstances'),BL]),
 ('implicitDeny','ec2:CreateTags','arn:aws:ec2:us-east-1::image/ami-1',[RT,CA('RegisterImage'),BL]),
 ('allowed','ecr:GetAuthorizationToken','*',[BL,RG]),
 ('implicitDeny','ecr:GetAuthorizationToken','*',[BL,RG_OTHER]),
]
def run(label, polist, cases, boundary=None):
    from concurrent.futures import ThreadPoolExecutor    # cases are independent API calls: run 8 at a time (output order is kept)
    def one(case):
        want,act,res,cx=case
        kw=dict(PolicyInputList=polist,ActionNames=[act],ResourceArns=[res])
        if boundary: kw['PermissionsBoundaryPolicyInputList']=[boundary]
        if cx: kw['ContextEntries']=[ctx_entry(e) for e in cx]
        try:
            got=IAM.simulate_custom_policy(**kw)['EvaluationResults'][0]['EvalDecision']
        except Exception as e:   # anything else is printed and counted as BAD, never hidden
            got=f'{type(e).__name__}: {e}'.replace('\n',' ')[:100]
        return case,got
    bad=0
    with ThreadPoolExecutor(8) as ex:
        for (want,act,res,cx),got in ex.map(one,cases):
            ok = (got==want)
            if not ok: bad+=1
            print(('OK  ' if ok else 'BAD ')+f'[{label}] {act} {res.split(":",5)[-1][:60]} -> {got} (want {want})')
    return bad
bad=run('ops',pols,tests)+run('boundary',[bpol],btests)+run('builder',[bldpol],bldtests,boundary=bpol)
summary=f'cases: ops {len(tests)} boundary {len(btests)} builder {len(bldtests)}'
# union: our positive ops cases with the EC2 lp ops policies (both prefixes) on the same role
EDIRS=(os.environ.get('EC2_RENDERED') or os.path.join(os.path.dirname(os.path.abspath(__file__)),'..','..','..','sample-ec2-nitrotpm-kms-attestation','lp','policy','rendered')).split(':')
epols={x:[pp for d in EDIRS for pp in load_ops(d,x)] for x in OTHERS}
found=[x for x in OTHERS if epols[x]]
if found:
    utests=[t for t in tests if t[0]=='allowed']
    bad+=run('union',pols+[pp for x in found for pp in epols[x]],utests)
    summary+=f' union {len(utests)} (with {"+".join(found)}, {sum(len(epols[x]) for x in found)} EC2 policies)'
else:
    summary+=' union skipped (no EC2 lp policies found in '+':'.join(EDIRS)+')'
print(summary,'bad',bad)
sys.exit(1 if bad else 0)
