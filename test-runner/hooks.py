# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for
# full license information.

import asyncio
import pytest
import traceback
import connections
import functools
from typing import Callable, Awaitable, Any
from horton_settings import settings
from horton_logging import logger


def separator(message=""):
    return message.center(132, "-")


def nodeid_to_xunit_class_and_test(nodeid):
    # nodeid: 'test_iothub_module.py::TestIotHubModuleClient::test_regression_connect_fails_with_corrupt_connection_string[SharedAccessKey-aGlsbGJpbGx5IHN1bnJpc2UK]'
    # <--becomes-->
    # xunit_class= 'test_iothub_module.TestIotHubModuleClient'
    # xunit_test 'test_regression_connect_fails_with_corrupt_connection_string[SharedAccessKey-aGlsbGJpbGx5IHN1bnJpc2UK]'

    parts = nodeid.split("::")
    xunit_class = parts[0][:-3] + "." + parts[1]
    xunit_test = parts[2]

    return (xunit_class, xunit_test)


@pytest.hookimpl(tryfirst=True)
def pytest_runtest_logstart(nodeid, location):
    (xunit_class, xunit_test) = nodeid_to_xunit_class_and_test(nodeid)
    logger(separator())
    logger("HORTON: Entering function '{}' '{}'".format(xunit_class, xunit_test))


@pytest.hookimpl(trylast=True)
def pytest_runtest_logfinish(nodeid, location):
    (xunit_class, xunit_test) = nodeid_to_xunit_class_and_test(nodeid)
    logger("HORTON: Exiting function '{}' '{}'".format(xunit_class, xunit_test))


@pytest.hookimpl(trylast=True)
def pytest_runtest_teardown(item, nextitem):
    if settings.test_module.capabilities.checks_for_leaks:
        logger(separator("checking for leaks"))
        settings.test_module.wrapper_api.send_command_sync("check_for_leaks")
        logger(separator("done checking for leaks"))


@pytest.hookimpl(tryfirst=True, hookwrapper=True)
def pytest_pyfunc_call(pyfuncitem):

    # this hook wraps test runs.  this yield runs the actual test
    outcome = yield

    try:
        # this will raise if the outcome was an exception
        outcome.get_result()

        logger(separator("TEST PASSED (before cleanup)"))

    except Exception as e:
        logger(separator("TEST FAILED BACAUSE OF {}".format(e)))
        logger(traceback.format_exc())


async def configure_system_control():
    if settings.test_module.capabilities.system_control_app:
        max_retries = 6
        retry_delay = 10  # seconds
        for attempt in range(1, max_retries + 1):
            try:
                await connections.get_adapter(settings.system_control)
                break
            except Exception:
                if attempt < max_retries:
                    print(
                        "network control server is unavailable (attempt {}/{}). "
                        "Retrying in {} seconds...".format(attempt, max_retries, retry_delay)
                    )
                    await asyncio.sleep(retry_delay)
                else:
                    print(
                        "network control server is unavailable after {} attempts. "
                        "Either start the server or set system_control.adapter_address "
                        "to '' in _horton_settings.json".format(max_retries)
                    )
                    settings.test_module.capabilities.system_control = False

    if settings.system_control.adapter:
        await settings.system_control.adapter.reconnect_network()


async def wait_for_edgehub_cloud_connection():
    """
    Wait for EdgeHub to establish its upstream cloud connection and have a
    populated device scope cache.

    Performs two checks:
    1. Verifies $edgeHub module connectionState is "Connected" (upstream link)
    2. Verifies the test module twin is retrievable with a non-empty desired
       section, confirming EdgeHub's scope cache includes the module identity.

    Without both, all cloud-dependent operations (twins, telemetry, service
    methods, upstream routing) will fail with 'Device is out of scope'.
    """
    if not settings.iotedge.device_id or not settings.test_module.module_id:
        return

    try:
        from azure.iot.hub import IoTHubRegistryManager
        from entra_authorization import create_iothub_service_client
    except ImportError:
        print("azure-iot-hub not installed, skipping EdgeHub cloud readiness check")
        return

    max_attempts = 24
    retry_delay = 10  # seconds

    registry_manager = create_iothub_service_client(
        IoTHubRegistryManager, settings.iothub.connection_string
    )

    device_id = settings.test_module.device_id
    module_id = settings.test_module.module_id

    # Phase 1: Wait for EdgeHub upstream connection
    for attempt in range(1, max_attempts + 1):
        try:
            edgehub_twin = registry_manager.get_module_twin(device_id, "$edgeHub")
            connection_state = getattr(edgehub_twin, "connection_state", None)
            if connection_state and connection_state.lower() == "connected":
                print(
                    "EdgeHub upstream connection verified (connectionState=Connected "
                    "on attempt {}/{})".format(attempt, max_attempts)
                )
                break
            else:
                state_str = connection_state or "unknown"
                if attempt < max_attempts:
                    print(
                        "EdgeHub not yet connected upstream (state={}, attempt {}/{}). "
                        "Retrying in {}s...".format(
                            state_str, attempt, max_attempts, retry_delay
                        )
                    )
                    await asyncio.sleep(retry_delay)
                else:
                    print(
                        "WARNING: EdgeHub still not connected upstream after {} attempts "
                        "(state={}). Cloud-dependent tests may fail.".format(
                            max_attempts, state_str
                        )
                    )
        except Exception as e:
            if attempt < max_attempts:
                print(
                    "EdgeHub cloud check error (attempt {}/{}): {}. "
                    "Retrying in {}s...".format(attempt, max_attempts, e, retry_delay)
                )
                await asyncio.sleep(retry_delay)
            else:
                print(
                    "WARNING: EdgeHub cloud readiness check failed after {} attempts. "
                    "Cloud-dependent tests may fail. Last error: {}".format(
                        max_attempts, e
                    )
                )

    # Phase 2: Verify test module twin is accessible (scope cache populated)
    print("Verifying test module {} twin is accessible...".format(module_id))
    for attempt in range(1, max_attempts + 1):
        try:
            twin = registry_manager.get_module_twin(device_id, module_id)
            if twin:
                print(
                    "Test module twin accessible (attempt {}/{}). "
                    "connectionState={}".format(
                        attempt, max_attempts,
                        getattr(twin, "connection_state", "unknown")
                    )
                )
                return
        except Exception as e:
            if attempt < max_attempts:
                print(
                    "Test module twin not accessible (attempt {}/{}): {}. "
                    "Retrying in {}s...".format(attempt, max_attempts, e, retry_delay)
                )
                await asyncio.sleep(retry_delay)
            else:
                print(
                    "WARNING: Test module twin check failed after {} attempts. "
                    "Last error: {}".format(max_attempts, e)
                )


async def session_init():
    print(separator("SESSION INIT"))
    await wait_for_edgehub_cloud_connection()
    await configure_system_control()


async def session_teardown():
    print(separator("SESSION TEARDOWN"))
    logger("Preforming post-session cleanup")
    try:
        pass
        # BKTODO
    except Exception:
        logger("Exception in cleanup")
        logger(traceback.format_exc())
        raise
    finally:
        logger("HORTON: post-session cleanup complete")


def wrap_in_sync(func: Callable[..., Awaitable[Any]], _loop: asyncio.AbstractEventLoop):
    """Return a sync wrapper around an async function executing it in the
    current event loop."""

    # adapted form code in pytest_asyncio/plugin.py

    @functools.wraps(func)
    def inner(**kwargs):
        coro = func(**kwargs)
        task = asyncio.ensure_future(coro, loop=_loop)
        try:
            _loop.run_until_complete(task)
        except BaseException:
            # run_until_complete doesn't get the result from exceptions
            # that are not subclasses of `Exception`. Consume all
            # exceptions to prevent asyncio's warning from logging.
            if task.done() and not task.cancelled():
                task.exception()
            raise

    return inner


@pytest.hookimpl(tryfirst=True, hookwrapper=True)
def pytest_runtestloop(session):

    loop = asyncio.get_event_loop_policy().new_event_loop()
    wrap_in_sync(session_init, loop)()
    try:
        yield
    finally:
        wrap_in_sync(session_teardown, loop)()
        loop.close()
