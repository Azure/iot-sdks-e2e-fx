# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for
# full license information.
"""
Microsoft Entra ID authorization for an IoT Hub created with local authentication
disabled, and for the Event Hub its telemetry is routed to.

The pipeline exports the access tokens of its service connection: IOTHUB_E2E_ACCESS_TOKEN
for https://iothubs.azure.net and IOTHUB_E2E_EVENTHUB_ACCESS_TOKEN for
https://eventhubs.azure.net. Without them, the shared access keys of the connection strings
are used.
"""

import base64
import json
import os
from azure.core.credentials import AccessToken
from connection_string import connection_string_to_dictionary

IOTHUB_ACCESS_TOKEN_VARIABLE = "IOTHUB_E2E_ACCESS_TOKEN"
EVENTHUB_ACCESS_TOKEN_VARIABLE = "IOTHUB_E2E_EVENTHUB_ACCESS_TOKEN"


def read_pipeline_variable(variable_name):
    """Returns environment variable variable_name, or None when it is empty or not set."""
    value = os.environ.get(variable_name, "")
    # Azure Pipelines leaves the macro, e.g. "$(IOTHUB-E2E-ACCESS-TOKEN)", when it is not set.
    if not value or value.startswith("$("):
        return None
    return value


def _read_access_token(variable_name):
    token = read_pipeline_variable(variable_name)
    if not token:
        return None
    payload = token.split(".")[1]
    payload += "=" * (-len(payload) % 4)
    expires_on = int(json.loads(base64.urlsafe_b64decode(payload))["exp"])
    return AccessToken(token, expires_on)


class AccessTokenCredential(object):
    """A TokenCredential that returns an access token obtained by the pipeline."""

    def __init__(self, access_token):
        self._access_token = access_token

    def get_token(self, *scopes, **kwargs):
        return self._access_token


class AsyncAccessTokenCredential(AccessTokenCredential):
    """An AsyncTokenCredential that returns an access token obtained by the pipeline."""

    async def get_token(self, *scopes, **kwargs):
        return self._access_token

    async def close(self):
        pass

    async def __aenter__(self):
        return self

    async def __aexit__(self, *args):
        pass


def get_iothub_credential():
    """Returns the IoT Hub service credential, or None to use shared access keys."""
    access_token = _read_access_token(IOTHUB_ACCESS_TOKEN_VARIABLE)
    return AccessTokenCredential(access_token) if access_token else None


def get_eventhub_async_credential():
    """Returns the Event Hubs credential, or None to use shared access keys."""
    access_token = _read_access_token(EVENTHUB_ACCESS_TOKEN_VARIABLE)
    return AsyncAccessTokenCredential(access_token) if access_token else None


def is_local_auth_disabled():
    return get_iothub_credential() is not None


def create_iothub_service_client(client_class, service_connection_string):
    """
    Creates an azure.iot.hub service client, e.g. IoTHubRegistryManager, for the hub of
    service_connection_string: with the IoT Hub access token when there is one, else with the
    connection string's shared access key.
    """
    credential = get_iothub_credential()
    if credential:
        host_name = connection_string_to_dictionary(service_connection_string)[
            "HostName"
        ]
        return client_class.from_token_credential(host_name, credential)
    return client_class.from_connection_string(service_connection_string)
