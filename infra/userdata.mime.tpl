MIME-Version: 1.0
Content-Type: multipart/mixed; boundary="BOUNDARY"

--BOUNDARY
Content-Type: application/node.eks.aws

apiVersion: node.eks.aws/v1alpha1
kind: NodeConfig
spec:
  cluster:
    name: __CLUSTER__
    apiServerEndpoint: __ENDPOINT__
    certificateAuthority: __CA__
    cidr: __CIDR__
--BOUNDARY--
