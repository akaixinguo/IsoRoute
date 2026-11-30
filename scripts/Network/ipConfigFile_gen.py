import sys, os
# set current script directory
current_dir = os.path.dirname(os.path.abspath(__file__))

# set config directory
config_path = sys.argv[3] if len(sys.argv) >= 4 else os.path.join(current_dir, 'config')

#get args from the system bash command
PlaneNum = int(sys.argv[1])
SatPerPlane = int(sys.argv[2])
print(PlaneNum, SatPerPlane) 

# # get interface's numerical ip address with sat index
# # address consturct as: (sat_1_i) 0 (sat_1_j) (sat_2_i) 0 (sat_2_j) (01/10)
# # the sat_x_i/j should be in range [1,2**7 -1] 
# # which support 127*127*127*127 link addressing at most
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

# get interface's ip addresss with sat index
# address constructed as: i1.j1.i2.(j*10 + 0b10/0b01)
# the i,j should be in range [1,31]
# which support at most 31*31 constellation
# interface positioin
#                         interface 1 
#                             |
#                             |
#                             |
# interface 4   ------------- O ---------------- interface 2
#                             | 
#                             |
#                             |
#                         interface 3
# def get_ip_numerical(sat_1_i, sat_1_j, sat_2_i, sat_2_j,interface):
#     ip = None
#     if all(0<i<2**5 for i in (sat_1_i, sat_1_j, sat_2_i, sat_2_j)):
#         ip = 10 << 24| sat_1_i<<(24 - 5) | sat_1_j<<(24 - 11) |\
#              sat_2_i<< 8 | sat_2_j <<2
#         if interface == 1 or interface == 2:
#             ip = ip + 1
#         elif interface == 3 or interface == 4:
#             ip = ip + 2
#         return ip
#     else:
#         print("i,j out of range!")
#         return ip

# convert int32 IP to string format
# default mask is 30
def get_ip_string(ip, mask=30):
    # Convert the 32-bit integer to its binary representation
    binary_ip = '{:032b}'.format(ip)
    # Split the binary into 4 octets
    octets = [binary_ip[i:i+8] for i in range(0, 32, 8)]
    # Convert each octet to decimal and join with dots to form the IP string
    ip_string = '.'.join(str(int(octet, 2)) for octet in octets)
    return ip_string+"/"+str(mask)

def get_ip(sat_1_i, sat_1_j, sat_2_i, sat_2_j, interface):
    ip = get_ip_numerical(sat_1_i, sat_1_j, sat_2_i, sat_2_j, interface)
    ip = get_ip_string(ip)

    return ip

def config_Sat_IP(i,j,PN,SN):
    veth_name = [None, None, None, None]
    veth_ip = []
    # port 1
    if j == SN:
        veth_name[0] = "vS"+str(i)+"_"+str(j) +"_S" +str(i)   +"_" +"1"
        veth_ip.append(get_ip(i,j,i,1,1))
    else:
        veth_name[0] =  "vS"+str(i)+"_"+str(j) +"_S" +str(i)   +"_" +str(j+1)
        veth_ip.append(get_ip(i,j,i,j+1,1))
    # port 2
    if i == PN:
        veth_name[1] = "vS"+str(i)+"_"+str(j) +"_S" +"1"      +"_" +str(j)
        veth_ip.append(get_ip(i,j,1,j,2))
    else:
        veth_name[1] = "vS"+str(i)+"_"+str(j) +"_S" +str(i+1) +"_" +str(j)
        veth_ip.append(get_ip(i,j,i+1,j,2))
    # port 3
    if j == 1:
        veth_name[2] = "vS"+str(i)+"_"+str(j) +"_S" +str(i)   +"_" + str(SN) 
        veth_ip.append(get_ip(i,SN,i,j,3))
    else:
        veth_name[2] = "vS"+str(i)+"_"+str(j) +"_S" +str(i)   +"_" +str(j-1)
        veth_ip.append(get_ip(i,j-1,i,j,3))
    # port 4
    if i == 1:
        veth_name[3] = "vS"+str(i)+"_"+str(j) +"_S" +str(PN) +"_" +str(j)
        veth_ip.append(get_ip(PN,j,i,j,4))
    else:
        veth_name[3] = "vS"+str(i)+"_"+str(j) +"_S" +str(i-1) +"_" +str(j)
        veth_ip.append(get_ip(i-1,j,i,j,4))
    return veth_name, veth_ip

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
        veth_name, veth_ip = config_Sat_IP(i,j,PlaneNum, SatPerPlane)
        for index in range(0,4):
            f.write(veth_name[index] + " " + veth_ip[index]+"\n")
            print(veth_name[index] + " " + veth_ip[index])
        f.close() 
