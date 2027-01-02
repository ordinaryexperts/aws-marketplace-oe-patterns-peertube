-include common.mk

update-common:
	wget -O common.mk https://raw.githubusercontent.com/ordinaryexperts/aws-marketplace-utilities/1.16.1/common.mk

REBRAND_SCRIPT_VERSION = 1.10.0
REBRAND_SCRIPT_URL = https://raw.githubusercontent.com/ordinaryexperts/aws-marketplace-utilities/$(REBRAND_SCRIPT_VERSION)/scripts

fetch-reprice-script:
	mkdir -p scripts
	wget -q -O scripts/marketplace_reprice.py     $(REBRAND_SCRIPT_URL)/marketplace_reprice.py
	wget -q -O scripts/marketplace_reprice_lib.py $(REBRAND_SCRIPT_URL)/marketplace_reprice_lib.py

marketplace-reprice-dry-run: build fetch-reprice-script
	docker compose run -w /code --rm devenv \
	  bash -c "PYTHONPATH=/code/scripts python3 /code/scripts/marketplace_reprice.py --dry-run"

marketplace-reprice: build fetch-reprice-script
	docker compose run -w /code --rm devenv \
	  bash -c "PYTHONPATH=/code/scripts python3 /code/scripts/marketplace_reprice.py"

deploy: build
	docker compose run -w /code/cdk --rm devenv cdk deploy \
	--require-approval never \
	--parameters AlbCertificateArn=arn:aws:acm:us-east-1:992593896645:certificate/943928d7-bfce-469c-b1bf-11561024580e \
	--parameters AlbIngressCidr=0.0.0.0/0 \
	--parameters AdminEmail=dylan@ordinaryexperts.com \
	--parameters AsgInstanceType=c7g.medium \
	--parameters AsgReprovisionString=20260720.1 \
	--parameters DnsHostname=peertube-${USER}.dev.patterns.ordinaryexperts.com \
	--parameters AsgAmiIdv330=ami-0981c4845f59b6450 \
	--parameters DnsRoute53HostedZoneName=dev.patterns.ordinaryexperts.com \
	--parameters SesCreateDomainIdentity=false
