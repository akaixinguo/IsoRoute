import sys, os
current_dir = os.path.dirname(os.path.abspath(__file__))
config_path = os.path.join(current_dir, 'config')
PlaneNum = int(sys.argv[1])
SatPerPlane = int(sys.argv[2])
print(PlaneNum, SatPerPlane)

def veth_ifname(a_i, a_j, b_i, b_j):
    return f"v{a_i:02x}{a_j:02x}{b_i:02x}{b_j:02x}"

def get_ip_numerical(sat_1_i, sat_1_j, sat_2_i, sat_2_j,interface):
    ip = None
    if all(0<i<2**7 for i in (sat_1_i, sat_1_j, sat_2_i, sat_2_j)):
        ip = sat_1_i<<(32 - 7) | sat_1_j<<(32 - 15) |\
             sat_2_i<<(32- 22) | sat_2_j <<2
        if interface == 1 or interface == 2:
            ip = ip + 1
        elif interface == 3 or interface == 4:
            ip = ip + 2
        return ip
    else:
        print("i,j out of range!")
        return ip

def get_ip_string(ip, mask=30):
    binary_ip = '{:032b}'.format(ip)
    octets = [binary_ip[i:i+8] for i in range(0, 32, 8)]
    ip_string = '.'.join(str(int(octet, 2)) for octet in octets)
    return ip_string+"/"+str(mask)

def get_ip(sat_1_i, sat_1_j, sat_2_i, sat_2_j, interface):
    ip = get_ip_numerical(sat_1_i, sat_1_j, sat_2_i, sat_2_j, interface)
    ip = get_ip_string(ip)
    return ip

def config_Sat_IP(i,j,PN,SN):
    veth_names = [None, None, None, None]
    veth_ip = []
    if j == SN:
        veth_names[0] = veth_ifname(i, j, i, 1)
        veth_ip.append(get_ip(i,j,i,1,1))
    else:
        veth_names[0] = veth_ifname(i, j, i, j + 1)
        veth_ip.append(get_ip(i,j,i,j+1,1))
    if i == PN:
        veth_names[1] = veth_ifname(i, j, 1, j)
        veth_ip.append(get_ip(i,j,1,j,2))
    else:
        veth_names[1] = veth_ifname(i, j, i + 1, j)
        veth_ip.append(get_ip(i,j,i+1,j,2))
    if j == 1:
        veth_names[2] = veth_ifname(i, j, i, SN)
        veth_ip.append(get_ip(i,SN,i,j,3))
    else:
        veth_names[2] = veth_ifname(i, j, i, j - 1)
        veth_ip.append(get_ip(i,j-1,i,j,3))
    if i == 1:
        veth_names[3] = veth_ifname(i, j, PN, j)
        veth_ip.append(get_ip(PN,j,i,j,4))
    else:
        veth_names[3] = veth_ifname(i, j, i - 1, j)
        veth_ip.append(get_ip(i-1,j,i,j,4))
    return veth_names, veth_ip

for i in range(1, PlaneNum+1):
    for j in range(1, SatPerPlane+1):
        path = config_path+ "/S"+str(i)+"_"+str(j)
        if not os.path.isdir(path):
            os.mkdir(path)
        print("Writting..."+path)
        if not os.path.exists(path+"/veth_ip.conf"):
            f = open(path+"/veth_ip.conf","x")
        else:
            f = open(path+"/veth_ip.conf","w")
        veth_names, veth_ip = config_Sat_IP(i,j,PlaneNum, SatPerPlane)
        for index in range(0,4):
            f.write(veth_names[index] + " " + veth_ip[index]+"\n")
            print(veth_names[index] + " " + veth_ip[index])
        f.close()
