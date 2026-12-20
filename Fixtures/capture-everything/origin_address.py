"""Address parsing shared by the capture fixture origins and certificate helper."""
import argparse
import ipaddress

LOOPBACK = "127.0.0.1"
LIMITED_BROADCAST = ipaddress.IPv4Address("255.255.255.255")


def origin_ip(value):
    error = "expected a concrete unicast IP literal without a zone identifier"
    if "%" in value:
        raise argparse.ArgumentTypeError(error)
    try:
        address = ipaddress.ip_address(value)
    except ValueError:
        raise argparse.ArgumentTypeError(error) from None

    endpoint = getattr(address, "ipv4_mapped", None) or address
    if endpoint.is_unspecified or endpoint.is_multicast or endpoint == LIMITED_BROADCAST:
        raise argparse.ArgumentTypeError(error)
    return str(address)
