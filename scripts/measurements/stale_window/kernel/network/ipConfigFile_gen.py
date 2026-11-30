import os
import sys

config_path = sys.argv[3] if len(sys.argv) >= 4 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "config")
plane_num = int(sys.argv[1])
sat_per_plane = int(sys.argv[2])


def get_ip_numerical(sat_1_i, sat_1_j, sat_2_i, sat_2_j, interface):
    if not all(0 < value < 2**7 for value in (sat_1_i, sat_1_j, sat_2_i, sat_2_j)):
        raise ValueError("plane or satellite index out of range")
    ip = sat_1_i << (32 - 7) | sat_1_j << (32 - 15) | sat_2_i << (32 - 22) | sat_2_j << 2
    if interface in (1, 2):
        ip += 1
    elif interface in (3, 4):
        ip += 2
    return ip


def get_ip_string(ip, mask=30):
    binary_ip = f"{ip:032b}"
    octets = [binary_ip[index:index + 8] for index in range(0, 32, 8)]
    return ".".join(str(int(octet, 2)) for octet in octets) + f"/{mask}"


def get_ip(sat_1_i, sat_1_j, sat_2_i, sat_2_j, interface):
    return get_ip_string(get_ip_numerical(sat_1_i, sat_1_j, sat_2_i, sat_2_j, interface))


def config_sat_ip(plane_index, sat_index, plane_count, sat_count):
    veth_name = [None, None, None, None]
    veth_ip = []

    if sat_index == sat_count:
        veth_name[0] = f"vS{plane_index}_{sat_index}_S{plane_index}_1"
        veth_ip.append(get_ip(plane_index, sat_index, plane_index, 1, 1))
    else:
        veth_name[0] = f"vS{plane_index}_{sat_index}_S{plane_index}_{sat_index + 1}"
        veth_ip.append(get_ip(plane_index, sat_index, plane_index, sat_index + 1, 1))

    if plane_index == plane_count:
        veth_name[1] = f"vS{plane_index}_{sat_index}_S1_{sat_index}"
        veth_ip.append(get_ip(plane_index, sat_index, 1, sat_index, 2))
    else:
        veth_name[1] = f"vS{plane_index}_{sat_index}_S{plane_index + 1}_{sat_index}"
        veth_ip.append(get_ip(plane_index, sat_index, plane_index + 1, sat_index, 2))

    if sat_index == 1:
        veth_name[2] = f"vS{plane_index}_{sat_index}_S{plane_index}_{sat_count}"
        veth_ip.append(get_ip(plane_index, sat_count, plane_index, sat_index, 3))
    else:
        veth_name[2] = f"vS{plane_index}_{sat_index}_S{plane_index}_{sat_index - 1}"
        veth_ip.append(get_ip(plane_index, sat_index - 1, plane_index, sat_index, 3))

    if plane_index == 1:
        veth_name[3] = f"vS{plane_index}_{sat_index}_S{plane_count}_{sat_index}"
        veth_ip.append(get_ip(plane_count, sat_index, plane_index, sat_index, 4))
    else:
        veth_name[3] = f"vS{plane_index}_{sat_index}_S{plane_index - 1}_{sat_index}"
        veth_ip.append(get_ip(plane_index - 1, sat_index, plane_index, sat_index, 4))

    return veth_name, veth_ip


for plane in range(1, plane_num + 1):
    for sat in range(1, sat_per_plane + 1):
        path = os.path.join(config_path, f"S{plane}_{sat}")
        os.makedirs(path, exist_ok=True)
        veth_name, veth_ip = config_sat_ip(plane, sat, plane_num, sat_per_plane)
        with open(os.path.join(path, "veth_ip.conf"), "w", encoding="utf-8") as handle:
            for index in range(4):
                handle.write(f"{veth_name[index]} {veth_ip[index]}\n")
